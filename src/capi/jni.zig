//! JNI bridge for `io.arrufat.trapezist.core.Native`. Built into `libtrapezist` for
//! Android and desktop JVM targets (`-Djni-jdk`). Native handles cross as `jlong`.
//!
//! Strings cross as UTF-16 (`NewString` / `GetStringChars`): JNI's UTF calls use modified
//! UTF-8, which mangles supplementary code points such as emoji.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("jni_c");
const core = @import("core");
const capi = @import("capi.zig");
const common = capi.common;
const render = capi.render;
const read_api = capi.read;
const annots = capi.annots;
const forms = capi.forms;
const text_edit = capi.text_edit;
const pages_api = capi.pages;
const tools = capi.tools;

const Status = capi.Status;
const Document = capi.Document;
const RenderContext = capi.RenderContext;
const allocator = common.allocator;
const secret = core.secret;

comptime {
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

const is_android = builtin.abi.isAndroid();
const Env = [*c]c.JNIEnv;
const NativeInterface = @typeInfo(@typeInfo(Env).pointer.child).pointer.child;
const Class = c.jclass;
const Object = c.jobject;
const String = c.jstring;

/// Invokes method `f` on the JNI function table.
fn jni(env: Env, comptime f: []const u8, args: anytype) Return(f) {
    return @call(.auto, @field(env.*.*, f).?, .{env} ++ args);
}

fn Return(comptime f: []const u8) type {
    const Fn = @typeInfo(@typeInfo(@FieldType(NativeInterface, f)).optional.child).pointer.child;
    return @typeInfo(Fn).@"fn".return_type.?;
}

/// Packs Zig values into a `jvalue` array according to each value's type.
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

const ClassEntry = struct { class: Class, init: c.jmethodID = null };
const pkg = "io/arrufat/trapezist/core/";

const ClassSpec = struct {
    class: [*:0]const u8,
    sig: ?[*:0]const u8 = null,
};

const ClassKey = enum {
    io_exception,
    password_exception,
    index_exception,
    argument_exception,
    out_of_memory,
    string,
    outline_item,
    link,
    search_match,
    annot,
    layer,
    choice_option,
    field_props,
    page_numbering,
    compare_change,
    compare_result,
    text_block,
    font_info,
    document_font,
    document_family,
    attachment_info,
    extracted_image,
    signature_info,
};

const class_specs = std.EnumArray(ClassKey, ClassSpec).init(.{
    .io_exception = .{ .class = "java/io/IOException", .sig = "(Ljava/lang/String;)V" },
    .password_exception = .{ .class = pkg ++ "PasswordException", .sig = "(Ljava/lang/String;)V" },
    .index_exception = .{ .class = "java/lang/IndexOutOfBoundsException", .sig = "(Ljava/lang/String;)V" },
    .argument_exception = .{ .class = "java/lang/IllegalArgumentException", .sig = "(Ljava/lang/String;)V" },
    .out_of_memory = .{ .class = "java/lang/OutOfMemoryError" },
    .string = .{ .class = "java/lang/String" },
    .outline_item = .{ .class = pkg ++ "OutlineItem", .sig = "(Ljava/lang/String;IFI)V" },
    .link = .{ .class = pkg ++ "Link", .sig = "(FFFFIFLjava/lang/String;)V" },
    .search_match = .{ .class = pkg ++ "SearchMatch", .sig = "(I[FLjava/lang/String;II)V" },
    .annot = .{ .class = pkg ++ "Annot", .sig = "(IIIZZFFFFFFFFFLjava/lang/String;Ljava/lang/String;JII)V" },
    .layer = .{ .class = pkg ++ "Layer", .sig = "(Ljava/lang/String;IIZZ)V" },
    .choice_option = .{ .class = pkg ++ "ChoiceOption", .sig = "(Ljava/lang/String;Ljava/lang/String;)V" },
    .field_props = .{ .class = pkg ++ "FieldProps", .sig = "(Ljava/lang/String;Ljava/lang/String;ZZZLjava/lang/String;[L" ++ pkg ++ "ChoiceOption;)V" },
    .page_numbering = .{ .class = pkg ++ "PageNumbering", .sig = "(IILjava/lang/String;I)V" },
    .compare_change = .{ .class = pkg ++ "CompareChange", .sig = "(IIILjava/lang/String;F)V" },
    .compare_result = .{ .class = pkg ++ "CompareResult", .sig = "(IIIII[L" ++ pkg ++ "CompareChange;)V" },
    .text_block = .{ .class = pkg ++ "TextBlock", .sig = "(FFFFFFLjava/lang/String;FZFFFFZFFFIIFFFZZ[I[F[Ljava/lang/String;F)V" },
    .font_info = .{ .class = pkg ++ "FontInfo", .sig = "(Ljava/lang/String;Ljava/lang/String;ZZ)V" },
    .document_font = .{ .class = pkg ++ "DocumentFont", .sig = "(ILjava/lang/String;Ljava/lang/String;IZZZ)V" },
    .document_family = .{ .class = pkg ++ "DocumentFamily", .sig = "(Ljava/lang/String;I[L" ++ pkg ++ "DocumentFont;)V" },
    .attachment_info = .{ .class = pkg ++ "AttachmentInfo", .sig = "(Ljava/lang/String;JII)V" },
    .extracted_image = .{ .class = pkg ++ "ExtractedImage", .sig = "([BZ)V" },
    .signature_info = .{ .class = pkg ++ "SignatureInfo", .sig = "(Ljava/lang/String;Ljava/lang/String;JLjava/lang/String;Ljava/lang/String;IIIIIJLjava/lang/String;IJIZ)V" },
});

/// Global JNI references populated once in `JNI_OnLoad`.
var J: std.EnumArray(ClassKey, ClassEntry) = undefined;
var J_bitmap: Class = undefined;
var J_bitmap_create: c.jmethodID = undefined;
var J_argb_8888: Object = undefined;

fn cls(key: ClassKey) Class {
    return J.get(key).class;
}

fn construct(env: Env, key: ClassKey, args: anytype) Object {
    const entry = J.get(key);
    return new(env, entry.class, entry.init, args);
}

fn globalClass(env: Env, name: [*:0]const u8) !Class {
    const local = jni(env, "FindClass", .{name}) orelse return error.Missing;
    defer jni(env, "DeleteLocalRef", .{local});
    return jni(env, "NewGlobalRef", .{local}) orelse error.Missing;
}

fn method(env: Env, class: Class, name: [*:0]const u8, signature: [*:0]const u8) !c.jmethodID {
    return jni(env, "GetMethodID", .{ class, name, signature }) orelse error.Missing;
}

fn onLoad(vm: [*c]c.JavaVM, _: ?*anyopaque) callconv(.c) c.jint {
    var env: Env = null;
    if (vm.*.*.GetEnv.?(vm, @ptrCast(&env), c.JNI_VERSION_1_6) != c.JNI_OK) return c.JNI_ERR;
    load(env) catch return c.JNI_ERR;
    return c.JNI_VERSION_1_6;
}

fn load(env: Env) !void {
    for (std.enums.values(ClassKey)) |key| {
        const spec = class_specs.get(key);
        const class = try globalClass(env, spec.class);
        J.set(key, .{
            .class = class,
            .init = if (spec.sig) |sig| try method(env, class, "<init>", sig) else null,
        });
    }
    if (is_android) {
        J_bitmap = try globalClass(env, "android/graphics/Bitmap");
        J_bitmap_create = jni(env, "GetStaticMethodID", .{ J_bitmap, "createBitmap", "(IILandroid/graphics/Bitmap$Config;)Landroid/graphics/Bitmap;" }) orelse
            return error.Missing;
        const config = jni(env, "FindClass", .{"android/graphics/Bitmap$Config"}) orelse return error.Missing;
        defer dropLocal(env, config);
        const argb = jni(env, "GetStaticFieldID", .{ config, "ARGB_8888", "Landroid/graphics/Bitmap$Config;" }) orelse return error.Missing;
        const argb_local = jni(env, "GetStaticObjectField", .{ config, argb }) orelse return error.Missing;
        defer dropLocal(env, argb_local);
        J_argb_8888 = jni(env, "NewGlobalRef", .{argb_local}) orelse return error.Missing;
    } else {
        J_bitmap = try globalClass(env, pkg ++ "NativeBitmap");
        J_bitmap_create = try method(env, J_bitmap, "<init>", "(II[B)V");
        J_argb_8888 = null;
    }
}

// ---- UTF-8 / UTF-16 String Marshalling ----

/// Decodes one UTF-8 code point at `s[i.*]`, advancing `i`; invalid sequences yield U+FFFD.
fn nextCodePoint(s: []const u8, i: *usize) u21 {
    const start = i.*;
    const len = std.unicode.utf8ByteSequenceLength(s[start]) catch {
        i.* = start + 1;
        return std.unicode.replacement_character;
    };
    if (start + len <= s.len) {
        if (std.unicode.utf8Decode(s[start .. start + len])) |cp| {
            i.* = start + len;
            return cp;
        } else |_| {}
    }
    i.* = start + 1;
    return std.unicode.replacement_character;
}

fn allocOrThrow(env: Env, comptime T: type, n: usize) ?[]T {
    return allocator.alloc(T, n) catch {
        _ = jni(env, "ThrowNew", .{ cls(.out_of_memory), "Out of memory" });
        return null;
    };
}

/// Converts UTF-8 `s` to a Java `String` using `std.unicode.utf8ToUtf16Le`, falling back
/// to lossy U+FFFD replacement on invalid UTF-8.
fn javaString(env: Env, s: []const u8) String {
    var stack: [256]c.jchar = undefined;
    const out: []c.jchar = if (s.len <= stack.len) &stack else allocOrThrow(env, c.jchar, s.len) orelse return null;
    defer if (s.len > stack.len) allocator.free(out);
    const n = std.unicode.utf8ToUtf16Le(out, s) catch blk: {
        var written: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const cp = nextCodePoint(s, &i);
            if (cp >= 0x10000) {
                const v = cp - 0x10000;
                out[written] = @intCast(0xD800 + (v >> 10));
                out[written + 1] = @intCast(0xDC00 + (v & 0x3FF));
                written += 2;
            } else {
                out[written] = @intCast(cp);
                written += 1;
            }
        }
        break :blk written;
    };
    return jni(env, "NewString", .{ out.ptr, @as(c.jsize, @intCast(n)) });
}

/// UTF-16 code-unit length of `s` matching `javaString`.
fn utf16Length(s: []const u8) c.jint {
    var n: c.jint = 0;
    var i: usize = 0;
    while (i < s.len) n += if (nextCodePoint(s, &i) >= 0x10000) 2 else 1;
    return n;
}

fn cString(env: Env, s: ?[*:0]const u8) String {
    return javaString(env, std.mem.span(s orelse return null));
}

fn nextUnit(units: []const c.jchar, i: *usize, valid: *bool) u21 {
    const u = units[i.*];
    i.* += 1;
    if (std.unicode.utf16IsHighSurrogate(u) and i.* < units.len and std.unicode.utf16IsLowSurrogate(units[i.*])) {
        defer i.* += 1;
        return std.unicode.utf16DecodeSurrogatePair(&.{ u, units[i.*] }) catch unreachable;
    }
    if (std.unicode.utf16IsHighSurrogate(u) or std.unicode.utf16IsLowSurrogate(u)) {
        valid.* = false;
        return std.unicode.replacement_character;
    }
    return u;
}

/// Converts a Java `String` to a NUL-terminated UTF-8 copy (or null). Allocates exact
/// final size once (never reallocates) so password buffers can be wiped cleanly on free.
fn optUtf8(env: Env, str: String) error{OutOfMemory}!?[:0]u8 {
    if (str == null) return null;
    const len: usize = @intCast(jni(env, "GetStringLength", .{str}));
    const chars = jni(env, "GetStringChars", .{ str, null }) orelse return error.OutOfMemory;
    defer jni(env, "ReleaseStringChars", .{ str, chars });
    const units = chars[0..len];
    var size: usize = 0;
    var valid = true;
    var i: usize = 0;
    while (i < len) size += std.unicode.utf8CodepointSequenceLength(nextUnit(units, &i, &valid)) catch unreachable;
    const out = allocator.allocSentinel(u8, size, 0) catch {
        _ = jni(env, "ThrowNew", .{ cls(.out_of_memory), "No memory for a string" });
        return error.OutOfMemory;
    };
    if (valid) {
        _ = std.unicode.utf16LeToUtf8(out, units) catch unreachable;
    } else {
        var n: usize = 0;
        var dummy = true;
        i = 0;
        while (i < len) n += std.unicode.utf8Encode(nextUnit(units, &i, &dummy), out[n..]) catch unreachable;
    }
    return out;
}

/// Converts a required Java `String` to UTF-8; throws `IllegalArgumentException` if null.
fn utf8(env: Env, str: String) ?[:0]u8 {
    if (str == null) {
        throwMessage(env, .argument_exception, "A string is required");
        return null;
    }
    return optUtf8(env, str) catch null;
}

fn optUtf8At(env: Env, array: c.jobjectArray, i: usize) error{OutOfMemory}!?[:0]u8 {
    const str = jni(env, "GetObjectArrayElement", .{ array, @as(c.jsize, @intCast(i)) });
    defer dropLocal(env, str);
    return optUtf8(env, @ptrCast(str));
}

fn utf8At(env: Env, array: c.jobjectArray, i: usize) ?[:0]u8 {
    const str = jni(env, "GetObjectArrayElement", .{ array, @as(c.jsize, @intCast(i)) });
    defer dropLocal(env, str);
    return utf8(env, @ptrCast(str));
}

const style_ints = 10;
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

fn ptr(s: ?[:0]u8) ?[*:0]const u8 {
    return if (s) |t| t.ptr else null;
}

fn fileSource(path: [:0]const u8, password: ?[:0]u8) capi.Source {
    return .{ .path = path.ptr, .password = ptr(password) };
}

fn fileDest(path: [:0]const u8) capi.Dest {
    return .{ .path = path.ptr };
}

// ---- Error & Array Helpers ----

fn throwMessage(env: Env, key: ClassKey, msg: [*:0]const u8) void {
    const ex = J.get(key);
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

fn throwStatus(env: Env, st: Status, detail: ?[*:0]const u8, fallback: [*:0]const u8) void {
    const msg = if (detail) |d| (if (d[0] != 0) d else fallback) else fallback;
    switch (st) {
        .needs_password => throwMessage(env, .password_exception, msg),
        .out_of_range => throwMessage(env, .index_exception, msg),
        .invalid_argument => throwMessage(env, .argument_exception, msg),
        .out_of_memory => {
            _ = jni(env, "ThrowNew", .{ cls(.out_of_memory), msg });
        },
        else => throwMessage(env, .io_exception, msg),
    }
}

const ErrBuf = struct {
    bytes: [256]u8 = @splat(0),

    fn check(self: *const ErrBuf, env: Env, st: Status, fallback: [*:0]const u8) bool {
        if (st == .ok) return true;
        throwStatus(env, st, @ptrCast(&self.bytes), fallback);
        return false;
    }
};

fn read(env: Env, st: Status, fallback: [*:0]const u8) bool {
    if (st == .ok) return true;
    throwStatus(env, st, null, fallback);
    return false;
}

fn edited(env: Env, st: Status, doc: c.jlong, fallback: [*:0]const u8) bool {
    if (st == .ok) return true;
    const detail = switch (st) {
        .edit_failed, .save_failed, .read_failed => capi.tpz_last_error(handle(Document, doc)),
        else => null,
    };
    throwStatus(env, st, detail, fallback);
    return false;
}

fn pageOrThrow(env: Env, d: *const Document, page: c.jint, fallback: [*:0]const u8) ?usize {
    return common.pageIndex(d, page) orelse {
        throwStatus(env, .out_of_range, null, fallback);
        return null;
    };
}

fn floats(env: Env, array: c.jfloatArray, comptime n: usize, what: [*:0]const u8) ?[n]f32 {
    if (array == null or jni(env, "GetArrayLength", .{array}) != n) {
        throwMessage(env, .argument_exception, what);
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

/// Pinned elements of a primitive Java array; release via `defer e.release(env)`.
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
        throwMessage(env, .argument_exception, "Rectangles are four floats each");
        return null;
    }
    return r;
}

fn rects(e: Elements(c.jfloat)) ?[*]const capi.Rect {
    return @ptrCast(e.ptr());
}

/// Builds a Java `Object[]` of `class` by invoking `maker(env, item)` for each element.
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

const StyleRuns = struct {
    runs: []capi.StyleRun,
    names: []?[:0]u8,

    fn get(env: Env, run_ints: c.jintArray, run_floats: c.jfloatArray, run_names: c.jobjectArray) ?StyleRuns {
        const ints = Elements(c.jint).get(env, run_ints) orelse return null;
        defer ints.release(env);
        const fl = Elements(c.jfloat).get(env, run_floats) orelse return null;
        defer fl.release(env);
        const n_runs = ints.items.len / style_ints;
        if (ints.items.len % style_ints != 0 or fl.items.len != n_runs * style_floats or (n_runs > 0 and (run_names == null or jni(env, "GetArrayLength", .{run_names}) != n_runs))) {
            throwMessage(env, .argument_exception, "Style runs don't match");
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

fn byteArrayOut(env: Env, data: ?[*]u8, len: usize) c.jbyteArray {
    defer release(data);
    const bytes: []const c.jbyte = if (data) |d| @as([*]const c.jbyte, @ptrCast(d))[0..len] else &.{};
    return primitiveArray(env, c.jbyte, bytes);
}

fn dropLocal(env: Env, ref: Object) void {
    if (ref != null) jni(env, "DeleteLocalRef", .{ref});
}

fn sliceOrFail(env: Env, s: []const u8) error{Failed}!String {
    return javaString(env, s) orelse error.Failed;
}

fn optSliceOrFail(env: Env, s: ?[]const u8) error{Failed}!String {
    return if (s) |t| (javaString(env, t) orelse error.Failed) else null;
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

// ---- Native Methods ----

const Native = struct {
    pub fn open(env: Env, _: Class, path: String, password: String, em: c.jfloat, publisher_styles: c.jboolean, book_font: c.jint, max_store: c.jlong) callconv(.c) c.jlong {
        const p = utf8(env, path) orelse return 0;
        defer free(p);
        const pw = optUtf8(env, password) catch return 0;
        defer secret.free(allocator, pw);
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

    pub fn isReflowable(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(handle(Document, doc).isReflowable());
    }

    pub fn isPdf(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(handle(Document, doc).isPdf());
    }

    pub fn metadata(env: Env, _: Class, doc: c.jlong, key: String) callconv(.c) String {
        const k = utf8(env, key) orelse return null;
        defer free(k);
        var buf: [1024]u8 = undefined;
        const value = handle(Document, doc).metadata(k.ptr, &buf) orelse return null;
        return javaString(env, value);
    }

    pub fn metadataDate(env: Env, _: Class, doc: c.jlong, key: String) callconv(.c) c.jlong {
        const k = utf8(env, key) orelse return std.math.minInt(c.jlong);
        defer free(k);
        return handle(Document, doc).date(k.ptr) orelse std.math.minInt(c.jlong);
    }

    pub fn pageSizes(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jfloatArray {
        const sizes = handle(Document, doc).page_sizes;
        const out = jni(env, "NewFloatArray", .{@as(c.jsize, @intCast(sizes.len * 2))}) orelse return null;
        const elements = jni(env, "GetFloatArrayElements", .{ out, null }) orelse return null;
        const dst = elements[0 .. sizes.len * 2];
        for (sizes, 0..) |sz, i| {
            dst[2 * i] = sz.width;
            dst[2 * i + 1] = sz.height;
        }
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
        const ctx = render.tpz_render_context_new(handle(Document, doc)) orelse {
            throwStatus(env, .out_of_memory, null, "Can't make a render context");
            return 0;
        };
        return toHandle(ctx);
    }

    pub fn freeRenderContext(_: Env, _: Class, ctx: c.jlong) callconv(.c) void {
        if (ctx != 0) render.tpz_render_context_free(handle(RenderContext, ctx));
    }

    pub fn renderPage(env: Env, _: Class, doc: c.jlong, ctx: c.jlong, page: c.jint, scale: c.jfloat, rotation: c.jint, dark: c.jboolean, clip_x: c.jint, clip_y: c.jint, clip_w: c.jint, clip_h: c.jint) callconv(.c) Object {
        const clip: capi.Clip = .{ .x = clip_x, .y = clip_y, .w = clip_w, .h = clip_h };
        var pix: capi.Pixmap = undefined;
        const st = render.tpz_render_page(handle(Document, doc), handle(RenderContext, ctx), page, scale, rotation, dark != 0, if (clip_w > 0) &clip else null, &pix);
        return rendered(env, ctx, st, &pix);
    }

    pub fn renderThumbnail(env: Env, _: Class, doc: c.jlong, ctx: c.jlong, page: c.jint, width: c.jint, height: c.jint, dark: c.jboolean) callconv(.c) Object {
        var pix: capi.Pixmap = undefined;
        const st = render.tpz_render_thumbnail(handle(Document, doc), handle(RenderContext, ctx), page, width, height, dark != 0, &pix);
        return rendered(env, ctx, st, &pix);
    }

    // ---- Reading (direct `core.Document` marshalling) ----

    pub fn outline(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        const items = handle(Document, doc).getOutline();
        return objects(env, cls(.outline_item), items, struct {
            fn make(e: Env, item: anytype) !Object {
                const title = try sliceOrFail(e, item.title);
                defer dropLocal(e, title);
                const page: c.jint = if (item.page) |p| @intCast(p) else -1;
                return construct(e, .outline_item, .{ title, page, item.y_pt, @as(c.jint, @intCast(item.depth)) }) orelse error.Failed;
            }
        }.make);
    }

    pub fn addBookmark(env: Env, _: Class, doc: c.jlong, title: String, page: c.jint, y: c.jfloat) callconv(.c) c.jint {
        const t = utf8(env, title) orelse return -1;
        defer free(t);
        var index: i32 = -1;
        _ = edited(env, read_api.tpz_add_bookmark(handle(Document, doc), t.ptr, page, y, &index), doc, "Can't add the bookmark");
        return index;
    }

    pub fn canEditBookmark(_: Env, _: Class, doc: c.jlong, index: c.jint, edit: c.jint) callconv(.c) c.jboolean {
        return jbool(read_api.tpz_can_edit_bookmark(handle(Document, doc), index, edit));
    }

    pub fn editBookmark(env: Env, _: Class, doc: c.jlong, index: c.jint, edit: c.jint, title: String) callconv(.c) c.jint {
        const t = optUtf8(env, title) catch return -1;
        defer free(t);
        var at: i32 = -1;
        _ = edited(env, read_api.tpz_edit_bookmark(handle(Document, doc), index, edit, ptr(t), &at), doc, "Can't change the bookmark");
        return at;
    }

    pub fn pageLabels(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        const d = handle(Document, doc);
        if (!d.hasPageLabels()) return null;
        const n = d.pageCount();
        const array = jni(env, "NewObjectArray", .{ @as(c.jsize, @intCast(n)), cls(.string), null }) orelse return null;
        for (0..n) |i| {
            const lbl = d.pageLabel(i) orelse continue;
            const obj = javaString(env, lbl) orelse return null;
            jni(env, "SetObjectArrayElement", .{ array, @as(c.jsize, @intCast(i)), obj });
            jni(env, "DeleteLocalRef", .{obj});
        }
        return array;
    }

    pub fn pageLinks(env: Env, _: Class, doc: c.jlong, page: c.jint) callconv(.c) c.jobjectArray {
        const d = handle(Document, doc);
        const i = pageOrThrow(env, d, page, "Can't read the page's links") orelse return null;
        return objects(env, cls(.link), d.getPageLinks(i), struct {
            fn make(e: Env, l: anytype) !Object {
                var target_page: c.jint = -1;
                var target_y: f32 = 0;
                var uri: String = null;
                switch (l.target) {
                    .internal => |t| {
                        target_page = @intCast(t.page);
                        target_y = t.y_pt;
                    },
                    .external => |u| uri = try sliceOrFail(e, u),
                }
                defer dropLocal(e, uri);
                return construct(e, .link, .{ l.rect.x0, l.rect.y0, l.rect.x1, l.rect.y1, target_page, target_y, uri }) orelse error.Failed;
            }
        }.make);
    }

    pub fn searchPage(env: Env, _: Class, doc: c.jlong, page: c.jint, query: String, flags: c.jint) callconv(.c) c.jobjectArray {
        const d = handle(Document, doc);
        const q = utf8(env, query) orelse return null;
        defer free(q);
        const i = pageOrThrow(env, d, page, "Can't search the page") orelse return null;
        const search = (read_api.searchNeedle(d, q.ptr, @bitCast(flags)) catch |e| {
            _ = read(env, common.status(e), "Can't search the page");
            return null;
        }) orelse return jni(env, "NewObjectArray", .{ 0, cls(.search_match), null });
        defer allocator.free(search.needle);

        var found: std.ArrayList(Document.SearchMatch) = .empty;
        defer {
            for (found.items) |m| m.deinit(allocator);
            found.deinit(allocator);
        }
        d.searchPage(allocator, i, search.needle, search.options, &found) catch |e| {
            _ = read(env, if (e == error.OutOfMemory) .out_of_memory else .read_failed, "Can't search the page");
            return null;
        };

        return objects(env, cls(.search_match), found.items, struct {
            page: c.jint,
            fn make(m: @This(), e: Env, match: Document.SearchMatch) !Object {
                const n_rects = 1 + match.more.len;
                const flat = allocOrThrow(e, c.jfloat, n_rects * 4) orelse return error.Failed;
                defer allocator.free(flat);
                flat[0..4].* = .{ match.rect.x0, match.rect.y0, match.rect.x1, match.rect.y1 };
                for (match.more, 0..) |r, k| flat[(k + 1) * 4 ..][0..4].* = .{ r.x0, r.y0, r.x1, r.y1 };
                const boxes = primitiveArray(e, c.jfloat, flat) orelse return error.Failed;
                defer dropLocal(e, boxes);
                const context = try optSliceOrFail(e, match.context);
                defer dropLocal(e, context);
                var start: c.jint = 0;
                var length: c.jint = 0;
                if (match.context) |text| {
                    // Convert UTF-8 byte offsets into UTF-16 indices for Kotlin Strings.
                    start = utf16Length(text[0..match.match_start]);
                    length = utf16Length(text[match.match_start..][0..match.match_len]);
                }
                return construct(e, .search_match, .{ m.page, boxes, context, start, length }) orelse error.Failed;
            }
        }{ .page = page });
    }

    pub fn countMatches(env: Env, _: Class, doc: c.jlong, query: String, flags: c.jint, pages: c.jintArray) callconv(.c) c.jintArray {
        const q = utf8(env, query) orelse return null;
        defer free(q);
        const list = Elements(c.jint).get(env, pages) orelse return null;
        defer list.release(env);
        const counts = allocOrThrow(env, i32, list.items.len) orelse return null;
        defer allocator.free(counts);
        const st = read_api.tpz_count_matches(handle(Document, doc), q.ptr, @bitCast(flags), list.ptr(), list.len(), if (counts.len > 0) counts.ptr else null);
        if (!read(env, st, "Can't search the pages")) return null;
        return primitiveArray(env, c.jint, counts);
    }

    pub fn textAt(_: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat) callconv(.c) c.jboolean {
        return jbool(read_api.tpz_text_at(handle(Document, doc), page, x, y));
    }

    pub fn snapSelection(env: Env, _: Class, doc: c.jlong, page: c.jint, points: c.jfloatArray, mode: c.jint) callconv(.c) void {
        var p = floats(env, points, 4, "Four coordinates, please") orelse return;
        if (!read(env, read_api.tpz_snap_selection(handle(Document, doc), page, &p[0], &p[1], &p[2], &p[3], mode), "Can't select there")) return;
        jni(env, "SetFloatArrayRegion", .{ points, 0, 4, &p });
    }

    pub fn selectionRects(env: Env, _: Class, doc: c.jlong, page: c.jint, ax: c.jfloat, ay: c.jfloat, bx: c.jfloat, by: c.jfloat) callconv(.c) c.jfloatArray {
        const d = handle(Document, doc);
        const i = pageOrThrow(env, d, page, "Can't select there") orelse return null;
        const boxes = d.highlightSelection(allocator, i, ax, ay, bx, by, .flow) catch {
            _ = read(env, .out_of_memory, "Can't select there");
            return null;
        };
        defer allocator.free(boxes);
        return primitiveArray(env, c.jfloat, @ptrCast(boxes));
    }

    pub fn selectionText(env: Env, _: Class, doc: c.jlong, page: c.jint, ax: c.jfloat, ay: c.jfloat, bx: c.jfloat, by: c.jfloat) callconv(.c) String {
        const d = handle(Document, doc);
        const i = pageOrThrow(env, d, page, "Can't copy the text") orelse return null;
        const text = (d.copySelection(allocator, i, ax, ay, bx, by, .flow) catch {
            _ = read(env, .out_of_memory, "Can't copy the text");
            return null;
        }) orelse return null;
        defer allocator.free(text);
        return javaString(env, text);
    }

    pub fn wordsFrom(env: Env, _: Class, doc: c.jlong, page: c.jint, y: c.jfloat) callconv(.c) String {
        const d = handle(Document, doc);
        const i = pageOrThrow(env, d, page, "Can't read the page") orelse return null;
        const words = d.wordsFrom(allocator, i, y) orelse return null;
        defer allocator.free(words);
        return javaString(env, words);
    }

    pub fn findNear(env: Env, _: Class, doc: c.jlong, words: String, near: c.jint) callconv(.c) c.jfloatArray {
        const w = utf8(env, words) orelse return null;
        defer free(w);
        var page: i32 = -1;
        var y: f32 = 0;
        if (!read(env, read_api.tpz_find_near(handle(Document, doc), w.ptr, near, &page, &y), "Can't search the document")) return null;
        if (page < 0) return null;
        return primitiveArray(env, c.jfloat, &.{ @floatFromInt(page), y });
    }

    pub fn layers(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        const d = handle(Document, doc);
        if (!d.isPdf()) return jni(env, "NewObjectArray", .{ 0, cls(.layer), null });
        const items = d.layers(allocator) catch |e| {
            _ = edited(env, if (e == error.OutOfMemory) .out_of_memory else .read_failed, doc, "Can't read the layers");
            return null;
        };
        defer Document.freeLayers(allocator, items);
        return objects(env, cls(.layer), items, struct {
            fn make(e: Env, l: Document.Layer) !Object {
                const text = try sliceOrFail(e, l.text);
                defer dropLocal(e, text);
                return construct(e, .layer, .{ text, @as(c.jint, @intCast(l.depth)), @as(c.jint, @backingInt(l.kind)), jbool(l.shown), jbool(l.locked) }) orelse error.Failed;
            }
        }.make);
    }

    pub fn toggleLayer(env: Env, _: Class, doc: c.jlong, index: c.jint) callconv(.c) void {
        _ = edited(env, read_api.tpz_toggle_layer(handle(Document, doc), index), doc, "Can't show or hide the layer");
    }

    // ---- Annotations ----

    pub fn pageAnnots(env: Env, _: Class, doc: c.jlong, page: c.jint) callconv(.c) c.jobjectArray {
        const d = handle(Document, doc);
        const i = pageOrThrow(env, d, page, "Can't read the page's annotations") orelse return null;
        return objects(env, cls(.annot), d.getPageAnnots(i), struct {
            fn make(e: Env, a: anytype) !Object {
                const contents = try optSliceOrFail(e, a.contents);
                defer dropLocal(e, contents);
                const author = try optSliceOrFail(e, a.author);
                defer dropLocal(e, author);
                const font: c.jint = @backingInt(Document.FreeTextFont.of(std.mem.sliceTo(&a.font_name, 0)));
                return construct(e, .annot, .{
                    a.obj_num,  @as(c.jint, @backingInt(a.annot_type)), annots.widgetCode(a.widget_type), jbool(a.is_readonly), jbool(a.has_color),
                    a.rect.x0,  a.rect.y0,                              a.rect.x1,                        a.rect.y1,            a.color[0],
                    a.color[1], a.color[2],                             a.border_width,                   a.font_size,          contents,
                    author,     a.modified,                             a.in_reply_to,                    font,
                }) orelse error.Failed;
            }
        }.make);
    }

    pub fn setAnnotAuthor(env: Env, _: Class, name: String) callconv(.c) void {
        const n = optUtf8(env, name) catch return;
        defer free(n);
        annots.tpz_set_annot_author(ptr(n));
    }

    pub fn addTextMarkup(env: Env, _: Class, doc: c.jlong, page: c.jint, kind: c.jint, quads: c.jfloatArray, color: c.jfloatArray) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        const r = rectElements(env, quads) orelse return 0;
        defer r.release(env);
        var id: i32 = 0;
        _ = edited(env, annots.tpz_add_text_markup(handle(Document, doc), page, kind, rects(r), @divExact(r.len(), 4), &col, &id), doc, "Can't mark the text up");
        return id;
    }

    pub fn remark(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, kind: c.jint, color: c.jfloatArray) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        var changed: i32 = id;
        _ = edited(env, annots.tpz_remark(handle(Document, doc), page, &changed, kind, &col), doc, "Can't change the markup");
        return changed;
    }

    pub fn deleteAnnot(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint) callconv(.c) void {
        _ = edited(env, annots.tpz_delete_annot(handle(Document, doc), page, id), doc, "Can't delete the annotation");
    }

    pub fn addInk(env: Env, _: Class, doc: c.jlong, page: c.jint, strokes: c.jintArray, points: c.jfloatArray, width: c.jfloat, color: c.jfloatArray, opacity: c.jfloat) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        const counts = Elements(c.jint).get(env, strokes) orelse return 0;
        defer counts.release(env);
        const xy = Elements(c.jfloat).get(env, points) orelse return 0;
        defer xy.release(env);
        if (xy.items.len % 2 != 0) {
            throwMessage(env, .argument_exception, "Points are x, y pairs");
            return 0;
        }
        var id: i32 = 0;
        const st = annots.tpz_add_ink(handle(Document, doc), page, counts.ptr(), counts.len(), xy.ptr(), @divExact(xy.len(), 2), width, &col, opacity, &id);
        _ = edited(env, st, doc, "Can't add the drawing");
        return id;
    }

    pub fn setAnnotStyle(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, color: c.jfloatArray, width: c.jfloat) callconv(.c) void {
        const col = optRgb(env, color) catch return;
        _ = edited(env, annots.tpz_set_annot_style(handle(Document, doc), page, id, if (col) |*k| k else null, width), doc, "Can't change the annotation");
    }

    pub fn addNote(env: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat, color: c.jfloatArray, text: String) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        const t = utf8(env, text) orelse return 0;
        defer free(t);
        var id: i32 = 0;
        _ = edited(env, annots.tpz_add_note(handle(Document, doc), page, x, y, &col, t.ptr, &id), doc, "Can't add the note");
        return id;
    }

    pub fn setAnnotContents(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, text: String) callconv(.c) void {
        const t = utf8(env, text) orelse return;
        defer free(t);
        _ = edited(env, annots.tpz_set_annot_contents(handle(Document, doc), page, id, t.ptr), doc, "Can't change the note");
    }

    pub fn addReply(env: Env, _: Class, doc: c.jlong, page: c.jint, parent: c.jint, text: String) callconv(.c) c.jint {
        const t = utf8(env, text) orelse return 0;
        defer free(t);
        var id: i32 = 0;
        _ = edited(env, annots.tpz_add_reply(handle(Document, doc), page, parent, t.ptr, &id), doc, "Can't add the reply");
        return id;
    }

    pub fn addFreeText(env: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat, text: String, font: c.jint, size: c.jfloat, color: c.jfloatArray) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        const t = utf8(env, text) orelse return 0;
        defer free(t);
        var id: i32 = 0;
        _ = edited(env, annots.tpz_add_free_text(handle(Document, doc), page, x, y, t.ptr, font, size, &col, &id), doc, "Can't add the text");
        return id;
    }

    pub fn updateFreeText(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, text: String, font: c.jint, size: c.jfloat, color: c.jfloatArray) callconv(.c) void {
        const col = rgb(env, color) orelse return;
        const t = utf8(env, text) orelse return;
        defer free(t);
        _ = edited(env, annots.tpz_update_free_text(handle(Document, doc), page, id, t.ptr, font, size, &col), doc, "Can't change the text");
    }

    pub fn toggleWidget(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint) callconv(.c) void {
        _ = edited(env, forms.tpz_toggle_widget(handle(Document, doc), page, id), doc, "Can't change the field");
    }

    pub fn setTextWidgetValue(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, text: String) callconv(.c) void {
        const t = utf8(env, text) orelse return;
        defer free(t);
        _ = edited(env, forms.tpz_set_text_widget_value(handle(Document, doc), page, id, t.ptr), doc, "Can't fill the field in");
    }

    pub fn addSignature(env: Env, _: Class, doc: c.jlong, page: c.jint, path: String, x: c.jfloat, y: c.jfloat, max_w: c.jfloat, max_h: c.jfloat, ink: c.jfloatArray) callconv(.c) c.jint {
        const col = optRgb(env, ink) catch return 0;
        const p = utf8(env, path) orelse return 0;
        defer free(p);
        var id: i32 = 0;
        _ = edited(env, annots.tpz_add_signature(handle(Document, doc), page, p.ptr, x, y, max_w, max_h, if (col) |*k| k else null, &id), doc, "Can't add the signature");
        return id;
    }

    pub fn transformAnnot(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, matrix: c.jfloatArray, border_scale: c.jfloat) callconv(.c) void {
        const m = floats(env, matrix, 6, "A matrix has six numbers") orelse return;
        _ = edited(env, annots.tpz_transform_annot(handle(Document, doc), page, id, &m, border_scale), doc, "Can't move the annotation");
    }

    pub fn addImage(env: Env, _: Class, doc: c.jlong, page: c.jint, image: c.jbyteArray, x: c.jfloat, y: c.jfloat, max_w: c.jfloat, max_h: c.jfloat) callconv(.c) c.jint {
        const bytes = Elements(c.jbyte).get(env, image) orelse return 0;
        defer bytes.release(env);
        var id: i32 = 0;
        const st: Status = if (bytes.items.len == 0) .invalid_argument else annots.tpz_add_image_stamp_memory(handle(Document, doc), page, @ptrCast(bytes.items.ptr), bytes.items.len, x, y, max_w, max_h, &id);
        _ = edited(env, st, doc, "Can't add the picture");
        return id;
    }

    pub fn addShape(env: Env, _: Class, doc: c.jlong, page: c.jint, shape: c.jint, ax: c.jfloat, ay: c.jfloat, bx: c.jfloat, by: c.jfloat, color: c.jfloatArray, width: c.jfloat) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        var id: i32 = 0;
        _ = edited(env, annots.tpz_add_shape(handle(Document, doc), page, shape, ax, ay, bx, by, &col, width, &id), doc, "Can't draw the shape");
        return id;
    }

    pub fn hasRedactions(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(annots.tpz_has_redactions(handle(Document, doc)));
    }

    pub fn applyRedactions(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jint {
        var pages: i32 = 0;
        _ = edited(env, annots.tpz_apply_redactions(handle(Document, doc), &pages), doc, "Can't apply the redactions");
        return pages;
    }

    // ---- Pages ----

    pub fn deletePages(env: Env, _: Class, doc: c.jlong, pages: c.jintArray) callconv(.c) void {
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        _ = edited(env, pages_api.tpz_delete_pages(handle(Document, doc), list.ptr(), list.len()), doc, "Can't delete the pages");
    }

    pub fn movePages(env: Env, _: Class, doc: c.jlong, pages: c.jintArray, before: c.jint) callconv(.c) void {
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        _ = edited(env, pages_api.tpz_move_pages(handle(Document, doc), list.ptr(), list.len(), before), doc, "Can't move the pages");
    }

    pub fn rotatePages(env: Env, _: Class, doc: c.jlong, pages: c.jintArray, degrees: c.jint) callconv(.c) void {
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        _ = edited(env, pages_api.tpz_rotate_pages(handle(Document, doc), list.ptr(), list.len(), degrees), doc, "Can't turn the pages");
    }

    pub fn cropPages(env: Env, _: Class, doc: c.jlong, pages: c.jintArray, margin: c.jfloat, to_content: c.jboolean, same_size: c.jboolean) callconv(.c) void {
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        const st = pages_api.tpz_crop_pages(handle(Document, doc), list.ptr(), list.len(), margin, to_content != 0, same_size != 0);
        _ = edited(env, st, doc, "Can't crop the pages");
    }

    pub fn croppedPages(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jbooleanArray {
        const d = handle(Document, doc);
        const cropped = d.croppedPages(allocator) catch |e| {
            _ = edited(env, common.failed(e, .read_failed), doc, "Can't read the crops");
            return null;
        };
        defer allocator.free(cropped);
        return primitiveArray(env, c.jboolean, @ptrCast(cropped));
    }

    pub fn insertFile(env: Env, _: Class, doc: c.jlong, at: c.jint, path: String) callconv(.c) c.jint {
        const p = utf8(env, path) orelse return 0;
        defer free(p);
        var inserted: i32 = 0;
        _ = edited(env, pages_api.tpz_insert_file(handle(Document, doc), at, p.ptr, &inserted), doc, "Can't insert the pages");
        return inserted;
    }

    pub fn extractPages(env: Env, _: Class, doc: c.jlong, pages: c.jintArray, path: String) callconv(.c) void {
        const p = utf8(env, path) orelse return;
        defer free(p);
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        _ = edited(env, pages_api.tpz_extract_pages(handle(Document, doc), list.ptr(), list.len(), p.ptr), doc, "Can't write the pages");
    }

    // ---- Undo & Saving ----

    pub fn canUndo(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(handle(Document, doc).canUndo());
    }

    pub fn canRedo(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(handle(Document, doc).canRedo());
    }

    pub fn undo(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jintArray {
        var ch: capi.Changed = undefined;
        if (!edited(env, capi.tpz_undo(handle(Document, doc), &ch), doc, "Can't undo")) return null;
        return primitiveArray(env, c.jint, &.{ ch.kind, ch.page });
    }

    pub fn redo(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jintArray {
        var ch: capi.Changed = undefined;
        if (!edited(env, capi.tpz_redo(handle(Document, doc), &ch), doc, "Can't redo")) return null;
        return primitiveArray(env, c.jint, &.{ ch.kind, ch.page });
    }

    pub fn canSaveIncrementally(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(handle(Document, doc).canSaveIncrementally());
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
        if (!tools.ocrAvailable()) return jni(env, "NewObjectArray", .{ 0, cls(.string), null });
        const dir = core.ocr.dataDir(common.io()) orelse return jni(env, "NewObjectArray", .{ 0, cls(.string), null });
        const langs = core.ocr.languages(allocator, common.io(), dir) catch {
            _ = read(env, .out_of_memory, "Can't list OCR languages");
            return null;
        };
        defer {
            for (langs) |l| allocator.free(l);
            allocator.free(langs);
        }
        return objects(env, cls(.string), langs, sliceOrFail);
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
            throwMessage(env, .argument_exception, "Points are x, y pairs");
            return 0;
        }
        var id: i32 = 0;
        _ = edited(env, annots.tpz_add_polygon(handle(Document, doc), page, xy.ptr(), @divExact(xy.len(), 2), &col, width, &id), doc, "Can't draw the polygon");
        return id;
    }

    pub fn addCaret(env: Env, _: Class, doc: c.jlong, page: c.jint, x0: c.jfloat, y0: c.jfloat, x1: c.jfloat, y1: c.jfloat, color: c.jfloatArray, text: String) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        const t = optUtf8(env, text) catch return 0;
        defer free(t);
        var id: i32 = 0;
        _ = edited(env, annots.tpz_add_caret(handle(Document, doc), page, x0, y0, x1, y1, &col, ptr(t), &id), doc, "Can't add insertion mark");
        return id;
    }

    pub fn setStampImage(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, image: c.jbyteArray) callconv(.c) void {
        const bytes = Elements(c.jbyte).get(env, image) orelse return;
        defer bytes.release(env);
        const st: Status = if (bytes.items.len == 0) .invalid_argument else annots.tpz_set_stamp_image_memory(handle(Document, doc), page, id, @ptrCast(bytes.items.ptr), bytes.items.len);
        _ = edited(env, st, doc, "Can't change the image");
    }

    pub fn addRedactionEx(env: Env, _: Class, doc: c.jlong, page: c.jint, quads: c.jfloatArray, color: c.jfloatArray, text: String, repeat: c.jboolean) callconv(.c) c.jint {
        const col = optRgb(env, color) catch return 0;
        const t = optUtf8(env, text) catch return 0;
        defer free(t);
        const r = rectElements(env, quads) orelse return 0;
        defer r.release(env);
        var id: i32 = 0;
        const st = annots.tpz_add_redaction_ex(handle(Document, doc), page, rects(r), @divExact(r.len(), 4), if (col) |*k| k else null, ptr(t), repeat != 0, &id);
        _ = edited(env, st, doc, "Can't mark for redaction");
        return id;
    }

    pub fn setOverlayText(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, text: String) callconv(.c) void {
        const t = utf8(env, text) orelse return;
        defer free(t);
        _ = edited(env, annots.tpz_set_overlay_text(handle(Document, doc), page, id, t.ptr), doc, "Can't change overlay text");
    }

    pub fn overlayText(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint) callconv(.c) String {
        const d = handle(Document, doc);
        const i = pageOrThrow(env, d, page, "Can't read overlay text") orelse return null;
        var buf: [1024]u8 = undefined;
        const text = d.overlayText(i, id, &buf) orelse return null;
        return javaString(env, text);
    }

    pub fn setOverlayRepeat(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, repeat: c.jboolean) callconv(.c) void {
        _ = edited(env, annots.tpz_set_overlay_repeat(handle(Document, doc), page, id, repeat != 0), doc, "Can't change overlay repeat");
    }

    pub fn overlayRepeats(_: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint) callconv(.c) c.jboolean {
        return jbool(annots.tpz_overlay_repeats(handle(Document, doc), page, id));
    }

    pub fn copyAnnot(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint) callconv(.c) c.jbyteArray {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        if (!edited(env, annots.tpz_copy_annot(handle(Document, doc), page, id, &data, &len), doc, "Can't copy annotation")) return null;
        return byteArrayOut(env, data, len);
    }

    pub fn pasteAnnot(env: Env, _: Class, doc: c.jlong, page: c.jint, data: c.jbyteArray, has_pos: c.jboolean, x: c.jfloat, y: c.jfloat) callconv(.c) c.jint {
        const bytes = Elements(c.jbyte).get(env, data) orelse return 0;
        defer bytes.release(env);
        var id: i32 = 0;
        const st: Status = if (bytes.items.len == 0) .invalid_argument else annots.tpz_paste_annot(handle(Document, doc), page, @ptrCast(bytes.items.ptr), bytes.items.len, has_pos != 0, x, y, &id);
        _ = edited(env, st, doc, "Can't paste annotation");
        return id;
    }

    pub fn addLinks(env: Env, _: Class, doc: c.jlong, page: c.jint, quads: c.jfloatArray, uri: String) callconv(.c) void {
        const u = utf8(env, uri) orelse return;
        defer free(u);
        const r = rectElements(env, quads) orelse return;
        defer r.release(env);
        _ = edited(env, annots.tpz_add_links(handle(Document, doc), page, rects(r), @divExact(r.len(), 4), u.ptr), doc, "Can't add link");
    }

    pub fn addField(env: Env, _: Class, doc: c.jlong, page: c.jint, kind: c.jint, x0: c.jfloat, y0: c.jfloat, x1: c.jfloat, y1: c.jfloat, join: c.jint) callconv(.c) c.jint {
        var id: i32 = 0;
        _ = edited(env, forms.tpz_add_field(handle(Document, doc), page, kind, x0, y0, x1, y1, join, &id), doc, "Can't add form field");
        return id;
    }

    pub fn fieldProps(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint) callconv(.c) Object {
        const d = handle(Document, doc);
        const i = pageOrThrow(env, d, page, "Can't read field properties") orelse return null;
        const p = d.fieldProps(allocator, i, id) catch |e| {
            _ = edited(env, common.failed(e, .read_failed), doc, "Can't read field properties");
            return null;
        };
        defer Document.freeFieldProps(allocator, p);
        const choice_opts: []Document.ChoiceOption = d.choiceOptions(allocator, i, id) catch &.{};
        defer if (choice_opts.len > 0) Document.freeChoiceOptions(allocator, choice_opts);
        const opts = objects(env, cls(.choice_option), choice_opts, struct {
            fn make(e: Env, o: Document.ChoiceOption) !Object {
                const lbl = try sliceOrFail(e, o.label);
                defer dropLocal(e, lbl);
                const val = try sliceOrFail(e, o.value);
                defer dropLocal(e, val);
                return construct(e, .choice_option, .{ lbl, val }) orelse error.Failed;
            }
        }.make) orelse return null;
        defer dropLocal(env, opts);
        const name = javaString(env, p.name) orelse return null;
        defer dropLocal(env, name);
        const tooltip = javaString(env, p.tooltip) orelse return null;
        defer dropLocal(env, tooltip);
        const value = javaString(env, p.value) orelse return null;
        defer dropLocal(env, value);
        return construct(env, .field_props, .{ name, tooltip, jbool(p.read_only), jbool(p.required), jbool(p.multiline), value, opts });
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
        var opt_labels: [][:0]u8 = &.{};
        var opt_vals: [][:0]u8 = &.{};
        var c_opts: []capi.ChoiceOption = &.{};
        var made: usize = 0;
        defer {
            for (0..made) |idx| {
                allocator.free(opt_labels[idx]);
                allocator.free(opt_vals[idx]);
            }
            if (opt_labels.len > 0) allocator.free(opt_labels);
            if (opt_vals.len > 0) allocator.free(opt_vals);
            if (c_opts.len > 0) allocator.free(c_opts);
        }
        if (has_opts) {
            const count: usize = @intCast(jni(env, "GetArrayLength", .{option_labels}));
            if (count != @as(usize, @intCast(jni(env, "GetArrayLength", .{option_values})))) {
                throwMessage(env, .argument_exception, "Option labels and values must have the same length");
                return;
            }
            if (count > 0) {
                opt_labels = allocOrThrow(env, [:0]u8, count) orelse return;
                opt_vals = allocOrThrow(env, [:0]u8, count) orelse return;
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
        _ = edited(env, forms.tpz_set_field_props(handle(Document, doc), page, id, &fp, has_opts), doc, "Can't update field properties");
    }

    pub fn hasFormFields(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(forms.tpz_has_form_fields(handle(Document, doc)));
    }

    pub fn exportFormData(env: Env, _: Class, doc: c.jlong, format: c.jint, pdf_name: String) callconv(.c) c.jbyteArray {
        const n = utf8(env, pdf_name) orelse return null;
        defer free(n);
        var data: ?[*]u8 = null;
        var len: usize = 0;
        if (!edited(env, forms.tpz_export_form_data(handle(Document, doc), format, n.ptr, &data, &len), doc, "Can't export form data")) return null;
        return byteArrayOut(env, data, len);
    }

    pub fn importFormData(env: Env, _: Class, doc: c.jlong, data: c.jbyteArray) callconv(.c) c.jint {
        const bytes = Elements(c.jbyte).get(env, data) orelse return 0;
        defer bytes.release(env);
        var filled: i32 = 0;
        const st: Status = if (bytes.items.len == 0) .invalid_argument else forms.tpz_import_form_data(handle(Document, doc), @ptrCast(bytes.items.ptr), bytes.items.len, &filled);
        _ = edited(env, st, doc, "Can't import form data");
        return filled;
    }

    pub fn textBlockAt(env: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat) callconv(.c) Object {
        const d = handle(Document, doc);
        const i = pageOrThrow(env, d, page, "Can't read text block") orelse return null;
        const line = d.paragraphAt(allocator, i, x, y) orelse return null;
        defer line.deinit(allocator);
        const line_fonts = d.lineFonts(allocator, i, line) orelse &.{};
        defer Document.LineFont.deinitAll(line_fonts, allocator);

        const text = javaString(env, line.text) orelse return null;
        defer dropLocal(env, text);
        const n_chars = std.unicode.utf8CountCodepoints(line.text) catch line.text.len;
        const ints = allocOrThrow(env, c.jint, line_fonts.len * style_ints) orelse return null;
        defer allocator.free(ints);
        const fl = allocOrThrow(env, c.jfloat, line_fonts.len * style_floats) orelse return null;
        defer allocator.free(fl);
        for (line_fonts, 0..) |f, k| {
            const end = if (k + 1 < line_fonts.len) line_fonts[k + 1].start else n_chars;
            const run = capi.StyleRun.of(f, end -| f.start, "");
            ints[k * style_ints ..][0..style_ints].* = styleInts(run);
            fl[k * style_floats ..][0..style_floats].* = styleFloats(run);
        }
        const run_ints = primitiveArray(env, c.jint, ints) orelse return null;
        defer dropLocal(env, run_ints);
        const run_floats = primitiveArray(env, c.jfloat, fl) orelse return null;
        defer dropLocal(env, run_floats);
        const names = objects(env, cls(.string), line_fonts, struct {
            fn make(e: Env, f: Document.LineFont) !Object {
                return sliceOrFail(e, f.family_name);
            }
        }.make) orelse return null;
        defer dropLocal(env, names);
        const band = line.band();
        const w: capi.Wrap = if (line.wrap) |wr| .of(wr) else std.mem.zeroes(capi.Wrap);
        return construct(env, .text_block, .{
            line.rect.x0,                          line.rect.y0,  line.rect.x1,  line.rect.y1,  line.origin.x,            line.origin.y,      text,     line.size,  jbool(line.recognized),
            band.x0,                               band.y0,       band.x1,       band.y1,       jbool(line.wrap != null), w.left,             w.right,  w.pitch,    w.alignment,
            @as(c.jint, @backingInt(line.family)), line.color[0], line.color[1], line.color[2], jbool(line.bold),         jbool(line.italic), run_ints, run_floats, names,
            line.spacing(),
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
        const para: ?capi.Wrap = if (wrap == null) null else blk: {
            const w = floats(env, wrap, 3, "Left, right and pitch, please") orelse return 0;
            break :blk .{ .left = w[0], .right = w[1], .pitch = w[2], .alignment = alignment };
        };
        var overflows = false;
        const st = text_edit.tpz_replace_text(handle(Document, doc), page, &rem, t.ptr, origin_x, origin_y, if (para) |*p| p else null, new_alignment, spacing, runs.runs.ptr, @intCast(runs.runs.len), recognized != 0, &overflows);
        _ = edited(env, st, doc, "Can't edit text on page");
        return jbool(overflows);
    }

    pub fn retypeWholeFont(env: Env, _: Class, doc: c.jlong, text: String, run_ints: c.jintArray, run_floats: c.jfloatArray, run_names: c.jobjectArray) callconv(.c) c.jlongArray {
        const runs = StyleRuns.get(env, run_ints, run_floats, run_names) orelse return null;
        defer runs.deinit();
        const t = utf8(env, text) orelse return null;
        defer free(t);
        var run: i32 = -1;
        var bytes: i64 = 0;
        if (!read(env, text_edit.tpz_retype_whole_font(handle(Document, doc), t.ptr, runs.runs.ptr, @intCast(runs.runs.len), &run, &bytes), "Can't look at the fonts")) return null;
        if (run < 0) return null;
        return primitiveArray(env, c.jlong, &.{ run, bytes });
    }

    pub fn fontFamilies(env: Env, _: Class) callconv(.c) c.jobjectArray {
        const families = core.installed_fonts.families(common.io());
        const array = jni(env, "NewObjectArray", .{ @as(c.jsize, @intCast(families.len * 2)), cls(.string), null }) orelse return null;
        for (families, 0..) |f, i| {
            const name = javaString(env, f.name) orelse return null;
            jni(env, "SetObjectArrayElement", .{ array, @as(c.jsize, @intCast(2 * i)), name });
            jni(env, "DeleteLocalRef", .{name});
            const path = javaString(env, f.face(false, false).face.path) orelse return null;
            jni(env, "SetObjectArrayElement", .{ array, @as(c.jsize, @intCast(2 * i + 1)), path });
            jni(env, "DeleteLocalRef", .{path});
        }
        return array;
    }

    pub fn documentFamilies(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        const families = handle(Document, doc).documentFamilies(allocator, false) catch |e| {
            _ = read(env, common.failed(e, .invalid_argument), "Can't list the document's fonts");
            return null;
        };
        defer families.deinit(allocator);
        return objects(env, cls(.document_family), families.list, struct {
            fn make(e: Env, f: anytype) !Object {
                const name = try sliceOrFail(e, f.faces[0].family_name);
                defer dropLocal(e, name);
                const faces = objects(e, cls(.document_font), f.faces, face) orelse return error.Failed;
                defer dropLocal(e, faces);
                return construct(e, .document_family, .{ name, @as(c.jint, @backingInt(f.family)), faces }) orelse error.Failed;
            }

            fn face(e: Env, f: anytype) !Object {
                const name = try sliceOrFail(e, f.name);
                defer dropLocal(e, name);
                const family_name = try sliceOrFail(e, f.family_name);
                defer dropLocal(e, family_name);
                return construct(e, .document_font, .{ f.id, name, family_name, @as(c.jint, @backingInt(f.family)), jbool(f.bold), jbool(f.italic), jbool(f.has_file) }) orelse error.Failed;
            }
        }.make);
    }

    pub fn documentFontFile(env: Env, _: Class, doc: c.jlong, id: c.jint) callconv(.c) c.jbyteArray {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        if (!read(env, text_edit.tpz_document_font_file(handle(Document, doc), id, &data, &len), "Can't read the font")) return null;
        if (data == null) return null;
        return byteArrayOut(env, data, len);
    }

    pub fn tableAt(env: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat, csv: c.jboolean) callconv(.c) String {
        const d = handle(Document, doc);
        const i = pageOrThrow(env, d, page, "Can't extract table") orelse return null;
        const tables = d.tablesOn(allocator, i) catch {
            _ = read(env, .out_of_memory, "Can't extract table");
            return null;
        };
        defer Document.Table.freeAll(allocator, tables);
        for (tables) |t| {
            if (t.tight or !t.contains(x, y)) continue;
            const formatted = (if (csv != 0) t.csv(allocator) else t.tsv(allocator)) catch {
                _ = read(env, .out_of_memory, "Can't extract table");
                return null;
            };
            defer allocator.free(formatted);
            return javaString(env, formatted);
        }
        return null;
    }

    pub fn imageAt(_: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat) callconv(.c) c.jboolean {
        return jbool(read_api.tpz_image_at(handle(Document, doc), page, x, y));
    }

    pub fn extractImage(env: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat) callconv(.c) Object {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        var is_jpeg: bool = false;
        if (!read(env, read_api.tpz_extract_image(handle(Document, doc), page, x, y, &data, &len, &is_jpeg), "Can't extract image")) return null;
        if (data == null) return null;
        const arr = byteArrayOut(env, data, len) orelse return null;
        defer dropLocal(env, arr);
        return construct(env, .extracted_image, .{ arr, jbool(is_jpeg) });
    }

    pub fn renderAreaPng(env: Env, _: Class, doc: c.jlong, page: c.jint, x0: c.jfloat, y0: c.jfloat, x1: c.jfloat, y1: c.jfloat, scale: c.jfloat) callconv(.c) c.jbyteArray {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        if (!edited(env, render.tpz_render_area_png(handle(Document, doc), page, x0, y0, x1, y1, scale, &data, &len), doc, "Can't render area")) return null;
        return byteArrayOut(env, data, len);
    }

    pub fn pageNumbering(env: Env, _: Class, doc: c.jlong, page: c.jint) callconv(.c) Object {
        const d = handle(Document, doc);
        const i = pageOrThrow(env, d, page, "Can't read page numbering") orelse return null;
        const n = d.pageNumbering(allocator, i) orelse return null;
        defer n.deinit(allocator);
        const prefix = javaString(env, n.prefix) orelse return null;
        defer dropLocal(env, prefix);
        return construct(env, .page_numbering, .{ @as(c.jint, @intCast(n.first_page)), pages_api.numberStyleToInt(n.style), prefix, @as(c.jint, @intCast(n.start)) });
    }

    pub fn setPageNumbering(env: Env, _: Class, doc: c.jlong, page: c.jint, style: c.jint, prefix: String, start: c.jint) callconv(.c) void {
        const p = utf8(env, prefix) orelse return;
        defer free(p);
        _ = edited(env, pages_api.tpz_set_page_numbering(handle(Document, doc), page, style, p.ptr, start), doc, "Can't number pages");
    }

    pub fn removePageNumbering(env: Env, _: Class, doc: c.jlong, page: c.jint) callconv(.c) void {
        _ = edited(env, pages_api.tpz_remove_page_numbering(handle(Document, doc), page), doc, "Can't remove page numbering");
    }

    pub fn insertBlankPage(env: Env, _: Class, doc: c.jlong, at: c.jint, width: c.jfloat, height: c.jfloat) callconv(.c) void {
        _ = edited(env, pages_api.tpz_insert_blank_page(handle(Document, doc), at, width, height), doc, "Can't insert blank page");
    }

    pub fn fonts(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        const d = handle(Document, doc);
        if (!d.isPdf()) return jni(env, "NewObjectArray", .{ 0, cls(.font_info), null });
        const list = d.fonts(allocator) catch |e| {
            _ = edited(env, common.failed(e, .read_failed), doc, "Can't read fonts");
            return null;
        };
        defer allocator.free(list);
        return objects(env, cls(.font_info), list, struct {
            fn make(e: Env, f: anytype) !Object {
                const name = try sliceOrFail(e, std.mem.sliceTo(&f.name, 0));
                defer dropLocal(e, name);
                const kind = try sliceOrFail(e, std.mem.sliceTo(&f.type, 0));
                defer dropLocal(e, kind);
                return construct(e, .font_info, .{ name, kind, jbool(f.embedded != 0), jbool(f.subset != 0) }) orelse error.Failed;
            }
        }.make);
    }

    pub fn attachments(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        const d = handle(Document, doc);
        if (!d.isPdf()) return jni(env, "NewObjectArray", .{ 0, cls(.attachment_info), null });
        const list = d.attachments(allocator) catch |e| {
            _ = edited(env, common.failed(e, .read_failed), doc, "Can't read attachments");
            return null;
        };
        defer Document.freeAttachments(allocator, list);
        return objects(env, cls(.attachment_info), list, struct {
            fn make(e: Env, a: Document.Attachment) !Object {
                const name = try sliceOrFail(e, a.name);
                defer dropLocal(e, name);
                const page: c.jint, const idx_or_obj: c.jint = switch (a.place) {
                    .document => |idx| .{ -1, @intCast(idx) },
                    .annot => |ref| .{ @intCast(ref.page_index), ref.obj_num },
                };
                const size: i64 = if (a.size) |sz| @intCast(sz) else -1;
                return construct(e, .attachment_info, .{ name, size, page, idx_or_obj }) orelse error.Failed;
            }
        }.make);
    }

    pub fn attachmentData(env: Env, _: Class, doc: c.jlong, page: c.jint, index_or_obj_num: c.jint) callconv(.c) c.jbyteArray {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        if (!edited(env, read_api.tpz_attachment_data(handle(Document, doc), page, index_or_obj_num, &data, &len), doc, "Can't read attachment")) return null;
        return byteArrayOut(env, data, len);
    }

    pub fn addAttachment(env: Env, _: Class, doc: c.jlong, name: String, data: c.jbyteArray) callconv(.c) void {
        const n = utf8(env, name) orelse return;
        defer free(n);
        const bytes = Elements(c.jbyte).get(env, data) orelse return;
        defer bytes.release(env);
        const p: ?[*]const u8 = if (bytes.items.len > 0) @ptrCast(bytes.items.ptr) else null;
        _ = edited(env, read_api.tpz_add_attachment(handle(Document, doc), n.ptr, p, bytes.items.len), doc, "Can't attach file");
    }

    pub fn addAttachmentIcon(env: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat, name: String, data: c.jbyteArray) callconv(.c) c.jint {
        const n = utf8(env, name) orelse return 0;
        defer free(n);
        const bytes = Elements(c.jbyte).get(env, data) orelse return 0;
        defer bytes.release(env);
        const p: ?[*]const u8 = if (bytes.items.len > 0) @ptrCast(bytes.items.ptr) else null;
        var id: i32 = 0;
        _ = edited(env, read_api.tpz_add_attachment_icon(handle(Document, doc), page, x, y, n.ptr, p, bytes.items.len, &id), doc, "Can't attach file");
        return id;
    }

    pub fn removeAttachment(env: Env, _: Class, doc: c.jlong, page: c.jint, index_or_obj_num: c.jint) callconv(.c) void {
        _ = edited(env, read_api.tpz_remove_attachment(handle(Document, doc), page, index_or_obj_num), doc, "Can't remove attachment");
    }

    pub fn listSignatures(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        const d = handle(Document, doc);
        if (!d.isPdf()) return jni(env, "NewObjectArray", .{ 0, cls(.signature_info), null });
        const list = d.listSignatures(allocator) catch |e| {
            _ = edited(env, common.failed(e, .read_failed), doc, "Can't read signatures");
            return null;
        };
        defer Document.freeSignatures(allocator, list);
        return signatureInfos(env, list);
    }

    pub fn checkSignatures(env: Env, _: Class, path: String, password: String) callconv(.c) c.jobjectArray {
        const p = utf8(env, path) orelse return null;
        defer free(p);
        const pw = optUtf8(env, password) catch return null;
        defer secret.free(allocator, pw);
        const list = Document.offlineCheckedSignaturesOf(allocator, common.io(), p, pw) catch |e| {
            throwStatus(env, common.failed(e, .read_failed), null, "Can't check signatures");
            return null;
        };
        defer Document.freeSignatures(allocator, list);
        return signatureInfos(env, list);
    }

    pub fn hasRecognizedText(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(tools.tpz_has_recognized_text(handle(Document, doc)));
    }

    pub fn newTask(env: Env, _: Class) callconv(.c) c.jlong {
        const task = tools.tpz_task_new() orelse {
            throwStatus(env, .out_of_memory, null, "Can't make a task");
            return 0;
        };
        return toHandle(task);
    }

    pub fn freeTask(_: Env, _: Class, task: c.jlong) callconv(.c) void {
        if (task != 0) tools.tpz_task_free(handle(capi.Task, task));
    }

    pub fn stopTask(_: Env, _: Class, task: c.jlong) callconv(.c) void {
        tools.tpz_task_stop(handle(capi.Task, task));
    }

    pub fn taskDone(_: Env, _: Class, task: c.jlong) callconv(.c) c.jint {
        var done: i32 = 0;
        var total: i32 = 0;
        tools.tpz_task_progress(handle(capi.Task, task), &done, &total);
        return done;
    }

    pub fn recognizePages(env: Env, _: Class, doc: c.jlong, pages: c.jintArray, language: String, skip_text: c.jboolean, task: c.jlong) callconv(.c) c.jint {
        const lang = utf8(env, language) orelse return 0;
        defer free(lang);
        const list = Elements(c.jint).get(env, pages) orelse return 0;
        defer list.release(env);
        var recognized: i32 = 0;
        const t: ?*capi.Task = if (task != 0) handle(capi.Task, task) else null;
        _ = edited(env, tools.tpz_recognize_pages(handle(Document, doc), list.ptr(), list.len(), lang.ptr, skip_text != 0, t, &recognized), doc, "Can't recognize text");
        return recognized;
    }

    pub fn removeRecognizedText(env: Env, _: Class, doc: c.jlong, pages: c.jintArray) callconv(.c) c.jint {
        const list = Elements(c.jint).get(env, pages) orelse return 0;
        defer list.release(env);
        var removed: i32 = 0;
        _ = edited(env, tools.tpz_remove_recognized_text(handle(Document, doc), list.ptr(), list.len(), &removed), doc, "Can't remove recognized text");
        return removed;
    }

    pub fn needsRepair(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(handle(Document, doc).needsRepairOpen());
    }

    pub fn isUnrestricted(env: Env, _: Class, path: String, password: String) callconv(.c) c.jboolean {
        const p = utf8(env, path) orelse return 0;
        defer free(p);
        const pw = optUtf8(env, password) catch return 0;
        defer secret.free(allocator, pw);
        var out: bool = false;
        if (!read(env, tools.tpz_is_unrestricted(&fileSource(p, pw), &out), "Can't check permissions")) return 0;
        return jbool(out);
    }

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
        defer secret.free(allocator, pw);
        const u = optUtf8(env, user) catch return;
        defer secret.free(allocator, u);
        const o = optUtf8(env, owner) catch return;
        defer secret.free(allocator, o);
        const mt = optUtf8(env, mark_text) catch return;
        defer free(mt);
        if (int_params == null or jni(env, "GetArrayLength", .{int_params}) != 10) {
            throwMessage(env, .argument_exception, "Expected 10 int parameters");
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
        const st = tools.tpz_rewrite_ex(&fileSource(s, pw), &to, &opts, &err.bytes, err.bytes.len);
        _ = err.check(env, st, "Can't write the PDF");
    }

    pub fn merge(env: Env, _: Class, paths: c.jobjectArray, passwords: c.jobjectArray, dst: String) callconv(.c) void {
        if (paths == null) {
            throwMessage(env, .argument_exception, "Paths are required");
            return;
        }
        const d = utf8(env, dst) orelse return;
        defer free(d);
        const n: usize = @intCast(jni(env, "GetArrayLength", .{paths}));
        if (n == 0) {
            throwMessage(env, .argument_exception, "At least one PDF is required");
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
            secret.free(allocator, owned_pws[idx]);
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
        const st = tools.tpz_merge(sources.ptr, @intCast(n), &to, &err.bytes, err.bytes.len);
        _ = err.check(env, st, "Can't merge PDFs");
    }

    pub fn splitOpen(env: Env, _: Class, src: String, password: String) callconv(.c) c.jlong {
        const s = utf8(env, src) orelse return 0;
        defer free(s);
        const pw = optUtf8(env, password) catch return 0;
        defer secret.free(allocator, pw);
        var split: ?*capi.Split = null;
        var err: ErrBuf = .{};
        const st = tools.tpz_split_open(&fileSource(s, pw), &split, &err.bytes, err.bytes.len);
        if (!err.check(env, st, "Can't open PDF")) return 0;
        return toHandle(split.?);
    }

    pub fn splitPageCount(_: Env, _: Class, split: c.jlong) callconv(.c) c.jint {
        return tools.tpz_split_page_count(handle(capi.Split, split));
    }

    pub fn splitPart(env: Env, _: Class, split: c.jlong, pages: c.jintArray, dst: String) callconv(.c) void {
        const d = utf8(env, dst) orelse return;
        defer free(d);
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        var err: ErrBuf = .{};
        var to = fileDest(d);
        const st = tools.tpz_split_part(handle(capi.Split, split), list.ptr(), list.len(), &to, &err.bytes, err.bytes.len);
        _ = err.check(env, st, "Can't split PDF");
    }

    pub fn splitClose(_: Env, _: Class, split: c.jlong) callconv(.c) void {
        tools.tpz_split_close(handle(capi.Split, split));
    }

    pub fn exportFile(env: Env, _: Class, doc: c.jlong, format: c.jint, pages: c.jintArray, dpi: c.jint, name: String, dst: String) callconv(.c) void {
        const n = utf8(env, name) orelse return;
        defer free(n);
        const d = utf8(env, dst) orelse return;
        defer free(d);
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        var to = fileDest(d);
        _ = edited(env, tools.tpz_export(handle(Document, doc), format, list.ptr(), list.len(), dpi, n.ptr, &to), doc, "Can't export document");
    }

    pub fn compareAnalyze(env: Env, _: Class, old_path: String, old_password: String, new_path: String, new_password: String) callconv(.c) c.jlong {
        const op = utf8(env, old_path) orelse return 0;
        defer free(op);
        const opw = optUtf8(env, old_password) catch return 0;
        defer secret.free(allocator, opw);
        const np = utf8(env, new_path) orelse return 0;
        defer free(np);
        const npw = optUtf8(env, new_password) catch return 0;
        defer secret.free(allocator, npw);
        var cmp: ?*capi.Comparison = null;
        var err: ErrBuf = .{};
        const st = tools.tpz_compare_analyze(&fileSource(op, opw), &fileSource(np, npw), &cmp, &err.bytes, err.bytes.len);
        if (!err.check(env, st, "Can't compare PDFs")) return 0;
        return toHandle(cmp.?);
    }

    pub fn comparisonResult(env: Env, _: Class, cmp: c.jlong) callconv(.c) Object {
        const analysis = &handle(capi.Comparison, cmp).analysis;
        const n = analysis.count();
        const changes = jni(env, "NewObjectArray", .{ @as(c.jsize, @intCast(n)), cls(.compare_change), null }) orelse return null;
        defer dropLocal(env, changes);
        for (0..n) |i| {
            const label = analysis.label(allocator, .{}, i) catch {
                _ = read(env, .out_of_memory, "Can't compare PDFs");
                return null;
            };
            defer allocator.free(label);
            const lbl = javaString(env, label) orelse return null;
            defer dropLocal(env, lbl);
            const old_spot = analysis.spot(.old, i);
            const new_spot = analysis.spot(.new, i);
            const old_page: c.jint = if (old_spot) |s| @intCast(s.page) else -1;
            const new_page: c.jint = if (new_spot) |s| @intCast(s.page) else -1;
            const y: f32 = if (new_spot) |s| s.y else if (old_spot) |s| s.y else 0;
            const obj = construct(env, .compare_change, .{ @as(c.jint, @backingInt(analysis.kind(i))), old_page, new_page, lbl, y }) orelse return null;
            jni(env, "SetObjectArrayElement", .{ changes, @as(c.jsize, @intCast(i)), obj });
            jni(env, "DeleteLocalRef", .{obj});
        }
        const sum = analysis.summary();
        return construct(env, .compare_result, .{
            @as(c.jint, @intCast(sum.inserted)),
            @as(c.jint, @intCast(sum.deleted)),
            @as(c.jint, @intCast(sum.replaced)),
            @as(c.jint, @intCast(sum.pages_added)),
            @as(c.jint, @intCast(sum.pages_removed)),
            changes,
        });
    }

    pub fn comparisonWriteReport(env: Env, _: Class, cmp: c.jlong, dst: String) callconv(.c) void {
        const d = utf8(env, dst) orelse return;
        defer free(d);
        var err: ErrBuf = .{};
        var to = fileDest(d);
        const st = tools.tpz_comparison_write_report(handle(capi.Comparison, cmp), null, null, &to, &err.bytes, err.bytes.len);
        _ = err.check(env, st, "Can't write comparison report");
    }

    pub fn freeComparison(_: Env, _: Class, cmp: c.jlong) callconv(.c) void {
        tools.tpz_comparison_free(handle(capi.Comparison, cmp));
    }

    pub fn signDocument(env: Env, _: Class, src: String, password: String, cert_bytes: c.jbyteArray, cert_password: String, reason: String, location: String, dst: String) callconv(.c) void {
        const s = utf8(env, src) orelse return;
        defer free(s);
        const pw = optUtf8(env, password) catch return;
        defer secret.free(allocator, pw);
        const cpw = optUtf8(env, cert_password) catch return;
        defer secret.free(allocator, cpw);
        const r = optUtf8(env, reason) catch return;
        defer free(r);
        const l = optUtf8(env, location) catch return;
        defer free(l);
        const d = utf8(env, dst) orelse return;
        defer free(d);
        const cb = Elements(c.jbyte).get(env, cert_bytes) orelse return;
        defer cb.release(env);
        var err: ErrBuf = .{};
        const st: Status = if (cb.items.len == 0) .invalid_argument else tools.tpz_sign_document(s.ptr, ptr(pw), @ptrCast(cb.items.ptr), cb.items.len, ptr(cpw), ptr(r), ptr(l), d.ptr, &err.bytes, err.bytes.len);
        _ = err.check(env, st, "Can't sign PDF");
    }

    pub fn removeLatestSignature(env: Env, _: Class, src: String, password: String, dst: String) callconv(.c) void {
        const s = utf8(env, src) orelse return;
        defer free(s);
        const pw = optUtf8(env, password) catch return;
        defer secret.free(allocator, pw);
        const d = utf8(env, dst) orelse return;
        defer free(d);
        var err: ErrBuf = .{};
        var to = fileDest(d);
        const st = tools.tpz_remove_latest_signature(&fileSource(s, pw), &to, &err.bytes, err.bytes.len);
        _ = err.check(env, st, "Can't remove signature");
    }
};

fn signatureInfos(env: Env, items: []const Document.Signature) c.jobjectArray {
    return objects(env, cls(.signature_info), items, struct {
        fn make(e: Env, s: Document.Signature) !Object {
            const strs = read_api.signatureStrings(s);
            const signer = try sliceOrFail(e, strs[0]);
            defer dropLocal(e, signer);
            const issuer = try sliceOrFail(e, strs[1]);
            defer dropLocal(e, issuer);
            const reason = try sliceOrFail(e, strs[2]);
            defer dropLocal(e, reason);
            const location = try sliceOrFail(e, strs[3]);
            defer dropLocal(e, location);
            const server = try sliceOrFail(e, strs[4]);
            defer dropLocal(e, server);
            const ch = s.check;
            const stamp = if (ch) |ck| ck.timestamp else null;
            const verdict = common.sameTag(capi.SignatureVerdict, s.verdict());
            const severity = common.sameTag(capi.SignatureSeverity, s.severity());
            const timestamp: capi.SignatureTimestamp = if (stamp) |t| (if (t.holds) .holds else .untrusted) else .none;
            const revocation: capi.SignatureRevocation = if (s.revocationNote()) |n| common.sameTag(capi.SignatureRevocation, n) else .none;
            const changed_note: capi.SignatureChange = if (s.changeNote()) |cn| (if (cn) .changed else .unchanged) else .none;
            return construct(e, .signature_info, .{
                signer,
                issuer,
                s.date orelse 0,
                reason,
                location,
                @as(c.jint, if (s.page) |p| @intCast(p) else -1),
                s.widget orelse 0,
                @as(c.jint, @backingInt(verdict)),
                @as(c.jint, @backingInt(severity)),
                @as(c.jint, @backingInt(timestamp)),
                if (stamp) |t| t.time else 0,
                server,
                @as(c.jint, @backingInt(revocation)),
                if (ch) |ck| ck.revocation.revoked_at orelse 0 else 0,
                @as(c.jint, @backingInt(changed_note)),
                jbool(s.removable),
            }) orelse error.Failed;
        }
    }.make);
}

/// Copies a rendered RGBA pixmap into an Android `Bitmap` or desktop `NativeBitmap`.
fn bitmapOf(env: Env, pix: *const capi.Pixmap) Object {
    if (is_android) {
        const args = values(.{ pix.width, pix.height, J_argb_8888 });
        const bitmap = jni(env, "CallStaticObjectMethodA", .{ J_bitmap, J_bitmap_create, &args }) orelse return null;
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
    return new(env, J_bitmap, J_bitmap_create, .{ pix.width, pix.height, bytes });
}

fn rendered(env: Env, ctx: c.jlong, st: Status, pix: *capi.Pixmap) Object {
    if (st != .ok) {
        const detail = if (st == .render_failed) render.tpz_render_error(handle(RenderContext, ctx)) else null;
        throwStatus(env, st, detail, "Can't draw this page");
        return null;
    }
    defer render.tpz_pixmap_free(pix);
    return bitmapOf(env, pix);
}

comptime {
    @export(&onLoad, .{ .name = "JNI_OnLoad" });
    // Exported Native method names must not contain underscores (JNI escapes them).
    for (std.meta.declarations(Native)) |name| {
        @export(&@field(Native, name), .{ .name = "Java_io_arrufat_trapezist_core_Native_" ++ name });
    }
}
