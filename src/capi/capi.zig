//! C API over `core.Document` for non-GTK frontends (Android/JVM via JNI, Web via WASM).
//! Public contract and threading/memory rules are declared in `src/capi/trapezist.h`.

const std = @import("std");
const core = @import("core");
const mupdf = core.mupdf;
const signing = core.signing;

pub const common = @import("common.zig");
pub const render = @import("render.zig");
pub const read = @import("read.zig");
pub const annots = @import("annots.zig");
pub const forms = @import("forms.zig");
pub const text_edit = @import("text_edit.zig");
pub const pages = @import("pages.zig");
pub const tools = @import("tools.zig");

pub const Document = common.Document;
pub const Status = common.Status;
pub const OpenOptions = common.OpenOptions;
pub const Rect = common.Rect;
pub const Source = common.Source;
pub const Dest = common.Dest;
pub const Changed = common.Changed;
pub const Task = common.Task;
pub const Pixmap = render.Pixmap;
pub const Clip = render.Clip;
pub const RenderContext = render.RenderContext;
pub const OutlineItem = read.OutlineItem;
pub const Link = read.Link;
pub const SearchMatch = read.SearchMatch;
pub const Layer = read.Layer;
pub const FontInfo = read.FontInfo;
pub const Attachment = read.Attachment;
pub const Signature = read.Signature;
pub const SignatureVerdict = read.SignatureVerdict;
pub const SignatureSeverity = read.SignatureSeverity;
pub const SignatureTimestamp = read.SignatureTimestamp;
pub const SignatureRevocation = read.SignatureRevocation;
pub const SignatureChange = read.SignatureChange;
pub const Annot = annots.Annot;
pub const ChoiceOption = forms.ChoiceOption;
pub const FieldProps = forms.FieldProps;
pub const Wrap = text_edit.Wrap;
pub const StyleRun = text_edit.StyleRun;
pub const TextBlock = text_edit.TextBlock;
pub const FontFamily = text_edit.FontFamily;
pub const DocumentFont = text_edit.DocumentFont;
pub const DocumentFamily = text_edit.DocumentFamily;
pub const PageNumbering = pages.PageNumbering;
pub const RewriteOptions = tools.RewriteOptions;
pub const RewriteExOptions = tools.RewriteExOptions;
pub const Split = tools.Split;
pub const CompareChange = tools.CompareChange;
pub const CompareResult = tools.CompareResult;
pub const Comparison = tools.Comparison;

const allocator = common.allocator;
const version_z = @import("build_options").version ++ "";

// Zig 0.17 only emits `export fn` from imported files whose decls are referenced.
comptime {
    for (.{ render, read, annots, forms, text_edit, pages, tools }) |M| {
        for (std.meta.declarations(M)) |name| _ = &@field(M, name);
    }
    if (@import("build_options").has_jni) _ = @import("jni.zig");
}

// Wasm32 ABI layout assertions for all structs read or written by web/core.js.
comptime {
    if (@sizeOf(usize) == 4) {
        std.debug.assert(@sizeOf(OpenOptions) == 20 and @offsetOf(OpenOptions, "publisher_styles") == 8 and @offsetOf(OpenOptions, "book_font") == 12 and @offsetOf(OpenOptions, "max_store") == 16);
        std.debug.assert(@sizeOf(Pixmap) == 20 and @offsetOf(Pixmap, "width") == 8 and @offsetOf(Pixmap, "stride") == 16);
        std.debug.assert(@sizeOf(Clip) == 16 and @offsetOf(Clip, "h") == 12);
        std.debug.assert(@sizeOf(Rect) == 16 and @offsetOf(Rect, "y1") == 12);
        std.debug.assert(@sizeOf(Source) == 16 and @offsetOf(Source, "data") == 4 and @offsetOf(Source, "len") == 8 and @offsetOf(Source, "password") == 12);
        std.debug.assert(@sizeOf(Dest) == 12 and @offsetOf(Dest, "len") == 4 and @offsetOf(Dest, "path") == 8);
        std.debug.assert(@sizeOf(Changed) == 8 and @offsetOf(Changed, "page") == 4);
        std.debug.assert(@sizeOf(OutlineItem) == 16 and @offsetOf(OutlineItem, "depth") == 12);
        std.debug.assert(@sizeOf(Link) == 28 and @offsetOf(Link, "page") == 16 and @offsetOf(Link, "uri") == 24);
        std.debug.assert(@sizeOf(SearchMatch) == 20 and @offsetOf(SearchMatch, "context") == 8 and @offsetOf(SearchMatch, "match_len") == 16);
        std.debug.assert(@sizeOf(Layer) == 16 and @offsetOf(Layer, "shown") == 12 and @offsetOf(Layer, "locked") == 13);
        std.debug.assert(@sizeOf(Annot) == 80 and @offsetOf(Annot, "rect") == 16 and @offsetOf(Annot, "contents") == 52 and @offsetOf(Annot, "modified") == 64 and @offsetOf(Annot, "font") == 76);
        std.debug.assert(@sizeOf(ChoiceOption) == 8 and @offsetOf(ChoiceOption, "export_value") == 4);
        std.debug.assert(@sizeOf(FieldProps) == 24 and @offsetOf(FieldProps, "options") == 12 and @offsetOf(FieldProps, "read_only") == 20 and @offsetOf(FieldProps, "multiline") == 22);
        std.debug.assert(@sizeOf(Wrap) == 16 and @offsetOf(Wrap, "alignment") == 12);
        std.debug.assert(@sizeOf(StyleRun) == 56 and @offsetOf(StyleRun, "family_name") == 12 and @offsetOf(StyleRun, "size") == 16 and @offsetOf(StyleRun, "rgb") == 20 and @offsetOf(StyleRun, "highlight") == 32 and @offsetOf(StyleRun, "bold") == 44 and @offsetOf(StyleRun, "has_rgb") == 48 and @offsetOf(StyleRun, "has_highlight") == 49 and @offsetOf(StyleRun, "document_font") == 52);
        std.debug.assert(@sizeOf(TextBlock) == 100 and @offsetOf(TextBlock, "font_size") == 28 and @offsetOf(TextBlock, "wrapped") == 33 and @offsetOf(TextBlock, "band") == 36 and @offsetOf(TextBlock, "wrap") == 52 and @offsetOf(TextBlock, "family") == 68 and @offsetOf(TextBlock, "rgb") == 72 and @offsetOf(TextBlock, "bold") == 84 and @offsetOf(TextBlock, "italic") == 85 and @offsetOf(TextBlock, "runs") == 88 and @offsetOf(TextBlock, "n_runs") == 92 and @offsetOf(TextBlock, "spacing") == 96);
        std.debug.assert(@sizeOf(FontFamily) == 8 and @offsetOf(FontFamily, "path") == 4);
        std.debug.assert(@sizeOf(DocumentFont) == 20 and @offsetOf(DocumentFont, "family") == 12 and @offsetOf(DocumentFont, "bold") == 16 and @offsetOf(DocumentFont, "has_file") == 18);
        std.debug.assert(@sizeOf(DocumentFamily) == 16 and @offsetOf(DocumentFamily, "faces") == 8 and @offsetOf(DocumentFamily, "n_faces") == 12);
        std.debug.assert(@sizeOf(PageNumbering) == 16 and @offsetOf(PageNumbering, "prefix") == 8 and @offsetOf(PageNumbering, "start") == 12);
        std.debug.assert(@sizeOf(FontInfo) == 12 and @offsetOf(FontInfo, "embedded") == 8 and @offsetOf(FontInfo, "subset") == 9);
        std.debug.assert(@sizeOf(Attachment) == 24 and @offsetOf(Attachment, "name") == 8 and @offsetOf(Attachment, "page") == 12 and @offsetOf(Attachment, "index_or_obj_num") == 16);
        std.debug.assert(@sizeOf(Signature) == 80 and @offsetOf(Signature, "signer") == 24 and @offsetOf(Signature, "page") == 44 and @offsetOf(Signature, "removable") == 72);
        std.debug.assert(@sizeOf(RewriteOptions) == 24 and @offsetOf(RewriteOptions, "password") == 8 and @offsetOf(RewriteOptions, "deny_print") == 20);
        std.debug.assert(@sizeOf(RewriteExOptions) == 160 and @offsetOf(RewriteExOptions, "bates_start") == 24 and @offsetOf(RewriteExOptions, "mark_text") == 32 and @offsetOf(RewriteExOptions, "has_custom_compress") == 144 and @offsetOf(RewriteExOptions, "poster_marks") == 158);
        std.debug.assert(@sizeOf(CompareChange) == 20 and @offsetOf(CompareChange, "label") == 12 and @offsetOf(CompareChange, "y") == 16);
        std.debug.assert(@sizeOf(CompareResult) == 28 and @offsetOf(CompareResult, "changes") == 20 and @offsetOf(CompareResult, "change_count") == 24);
    }
}

pub export fn tpz_version() [*:0]const u8 {
    return version_z;
}

pub export fn tpz_ocr_available() bool {
    return tools.ocrAvailable();
}

pub export fn tpz_signing_available() bool {
    return signing.available;
}

pub export fn tpz_recolor_available() bool {
    return mupdf.can_recolor;
}

pub export fn tpz_free(p: ?*anyopaque) void {
    std.c.free(p);
}

pub export fn tpz_open_with_options(
    path: ?[*:0]const u8,
    options: ?*const OpenOptions,
    out_doc: ?*?*Document,
    err_buf: ?[*]u8,
    err_len: usize,
) Status {
    const p = path orelse return .invalid_argument;
    return open(.{ .path = std.mem.span(p) }, options, out_doc, err_buf, err_len);
}

pub export fn tpz_open_memory(
    data: ?[*]u8,
    len: usize,
    magic: ?[*:0]const u8,
    options: ?*const OpenOptions,
    out_doc: ?*?*Document,
    err_buf: ?[*]u8,
    err_len: usize,
) Status {
    const d = data orelse return .invalid_argument;
    const m = magic orelse {
        std.c.free(d);
        return .invalid_argument;
    };
    return open(.{ .memory = .{ .data = d, .len = len, .magic = std.mem.span(m) } }, options, out_doc, err_buf, err_len);
}

fn open(
    source: Document.Source,
    options: ?*const OpenOptions,
    out_doc: ?*?*Document,
    err_buf: ?[*]u8,
    err_len: usize,
) Status {
    const out = out_doc orelse {
        if (source == .memory) std.c.free(source.memory.data);
        return .invalid_argument;
    };
    out.* = null;
    const o: OpenOptions = if (options) |opts| opts.* else .{};
    const buf = common.errBuf(err_buf, err_len);
    const pw = common.optSpan(o.password);
    const font = std.enums.fromInt(Document.BookFont, o.book_font) orelse {
        if (source == .memory) std.c.free(source.memory.data);
        return .invalid_argument;
    };
    const book: Document.BookLayout = .{ .em = o.em, .document_css = o.publisher_styles, .font = font };
    const store = if (o.max_store == 0) Document.default_store else o.max_store;
    out.* = Document.openSource(allocator, common.io(), source, pw, book, store, buf) catch |err| return switch (err) {
        error.NeedsPassword => .needs_password,
        error.OutOfMemory => .out_of_memory,
        error.ContextInitFailed, error.OpenFailed, error.PageSizeFailed => .open_failed,
    };
    return .ok;
}

pub export fn tpz_close(doc: ?*Document) void {
    if (doc) |d| d.deinit();
}

pub export fn tpz_last_error(doc: *const Document) [*:0]const u8 {
    return @ptrCast(doc.lastError().ptr);
}

pub export fn tpz_page_count(doc: *const Document) i32 {
    return @intCast(doc.pageCount());
}

pub export fn tpz_is_pdf(doc: *const Document) bool {
    return doc.isPdf();
}

pub export fn tpz_is_reflowable(doc: *const Document) bool {
    return doc.isReflowable();
}

pub export fn tpz_needs_repair(doc: *Document) bool {
    return doc.needsRepairOpen();
}

pub export fn tpz_page_size(doc: *const Document, page: i32, width: *f32, height: *f32) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const size = doc.page_sizes[i];
    width.* = size.width;
    height.* = size.height;
    return .ok;
}

pub export fn tpz_metadata(doc: *Document, key: ?[*:0]const u8, buf: ?[*]u8, len: usize) bool {
    const out = (buf orelse return false)[0..len];
    if (out.len == 0) return false;
    out[0] = 0;
    const k = key orelse return false;
    const value = doc.metadata(k, out[0 .. out.len - 1]) orelse return false;
    // metadata() may return a slice of its own buffer or of `out`
    std.mem.copyForwards(u8, out[0..value.len], value);
    out[value.len] = 0;
    return true;
}

pub export fn tpz_metadata_date(doc: *Document, key: [*:0]const u8, seconds: *i64) bool {
    seconds.* = doc.date(key) orelse return false;
    return true;
}

pub export fn tpz_set_metadata(doc: *Document, key: [*:0]const u8, value: [*:0]const u8) Status {
    if (!doc.isPdf()) return .not_pdf;
    if (!std.mem.startsWith(u8, std.mem.span(key), "info:")) return .invalid_argument;
    doc.setMetadata(key, std.mem.span(value)) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_set_metadata_date(doc: *Document, key: [*:0]const u8, clear: bool, seconds: i64) Status {
    if (!doc.isPdf()) return .not_pdf;
    if (!std.mem.startsWith(u8, std.mem.span(key), "info:")) return .invalid_argument;
    if (clear) {
        doc.setMetadata(key, "") catch |e| return common.editFailed(e);
    } else {
        doc.setDate(key, seconds) catch |e| return common.editFailed(e);
    }
    return .ok;
}

pub export fn tpz_can_undo(doc: *Document) bool {
    return doc.canUndo();
}

pub export fn tpz_can_redo(doc: *Document) bool {
    return doc.canRedo();
}

pub export fn tpz_undo(doc: *Document, out: *Changed) Status {
    out.* = .{ .kind = 1, .page = -1 };
    if (!doc.canUndo()) return .invalid_argument;
    out.* = common.changed(doc.undo() catch |e| return common.editFailed(e));
    return .ok;
}

pub export fn tpz_redo(doc: *Document, out: *Changed) Status {
    out.* = .{ .kind = 1, .page = -1 };
    if (!doc.canRedo()) return .invalid_argument;
    out.* = common.changed(doc.redo() catch |e| return common.editFailed(e));
    return .ok;
}

pub export fn tpz_can_save_incrementally(doc: *Document) bool {
    return doc.canSaveIncrementally();
}

pub export fn tpz_save(doc: *Document, path: ?[*:0]const u8, incremental: bool) Status {
    const p = path orelse return .invalid_argument;
    doc.save(std.mem.span(p), incremental) catch |e| return common.failed(e, .save_failed);
    return .ok;
}

pub export fn tpz_save_memory(doc: *Document, incremental: bool, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const bytes = doc.saveToMemory(incremental) catch |e| return common.failed(e, .save_failed);
    common.setBytesOut(bytes, out, len);
    return .ok;
}

test {
    _ = @import("tests.zig");
}
