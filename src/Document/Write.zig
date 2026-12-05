//! Writing PDFs and pages out: saving, copies of pages, copies of files rewritten, and
//! pages exported to other formats. Each MuPDF call that may throw goes through the shim,
//! under fz_try, failing with error.MuPdf.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("mupdf");

const Context = mc.fz_context;
const Pdf = mc.pdf_document;
pub const Error = mupdf.Error || Allocator.Error;

/// As saving a whole new file: compressed, unused objects dropped
fn wholeFile() mc.pdf_write_options {
    var opts = mc.pdf_default_write_options;
    opts.do_compress = 1;
    opts.do_garbage = 1;
    return opts;
}

/// Save `pdf` at `path`, with only its changes appended when `incremental`
pub fn save(fz: *Context, pdf: *Pdf, path: [*:0]const u8, incremental: bool) mupdf.Error!void {
    var opts = if (incremental) mc.pdf_default_write_options else wholeFile();
    opts.do_incremental = @intFromBool(incremental);
    try mupdf.call(fz, .pdf_save_document, .{ pdf, path, &opts });
}

/// Write a new PDF at `path` holding copies of `pages` of `pdf`, in that order
pub fn extractPages(fz: *Context, pdf: *Pdf, pages: []const c_int, path: [*:0]const u8) mupdf.Error!void {
    const dst = try mupdf.call(fz, .pdf_create_document, .{}) orelse return mupdf.fail(fz, "out of memory");
    defer mc.pdf_drop_document(fz, dst);
    const map = try mupdf.call(fz, .pdf_new_graft_map, .{dst});
    defer mc.pdf_drop_graft_map(fz, map);
    for (pages) |p| try mupdf.call(fz, .pdf_graft_mapped_page, .{ map, @as(c_int, -1), pdf, p });
    const opts = wholeFile();
    try mupdf.call(fz, .pdf_save_document, .{ dst, path, &opts });
}

/// The PDF at `path`, unlocked with `password`: the caller drops it
fn openUnlocked(fz: *Context, path: [*:0]const u8, password: ?[*:0]const u8) mupdf.Error!*Pdf {
    const doc = try mupdf.call(fz, .pdf_open_document, .{path}) orelse return mupdf.fail(fz, "cannot open the document");
    errdefer mc.pdf_drop_document(fz, doc);
    // Asking authenticates with an empty password, so the one given comes last, for the
    // owner's to be in force
    const needs = try mupdf.call(fz, .pdf_needs_password, .{doc}) != 0;
    var ok = !needs;
    if (password) |p| if (p[0] != 0) {
        ok = try mupdf.call(fz, .pdf_authenticate_password, .{ doc, p }) != 0;
        // A wrong owner password for a PDF that opens without one
        if (!ok and !needs) ok = try mupdf.call(fz, .pdf_authenticate_password, .{ doc, "" }) != 0;
    };
    if (!ok) return mupdf.fail(fz, "cannot unlock the document");
    return doc;
}

/// Whether nothing is withheld from the reader: no restrictions, or the owner's password
/// given. Only then may its password be changed or taken away.
fn unrestricted(fz: *Context, doc: *Pdf) bool {
    const all = [_]c_int{
        mc.FZ_PERMISSION_PRINT,    mc.FZ_PERMISSION_PRINT_HQ, mc.FZ_PERMISSION_COPY,     mc.FZ_PERMISSION_EDIT,
        mc.FZ_PERMISSION_ANNOTATE, mc.FZ_PERMISSION_FORM,     mc.FZ_PERMISSION_ASSEMBLE,
    };
    for (all) |p| if (mc.pdf_has_permission(fz, doc, @intCast(p)) == 0) return false;
    return true;
}

/// Whether the PDF at `path`, opened with `password`, withholds nothing from its reader
pub fn isUnrestricted(fz: *Context, path: [*:0]const u8, password: ?[*:0]const u8) mupdf.Error!bool {
    const doc = try openUnlocked(fz, path, password);
    defer mc.pdf_drop_document(fz, doc);
    return unrestricted(fz, doc);
}

/// Whether the PDF at `path` is broken, and MuPDF repaired it to read it. It repairs a
/// file as it reads it: on opening, or on reaching an object it can't find, so every page
/// is looked up.
pub fn needsRepair(fz: *Context, path: [*:0]const u8, password: ?[*:0]const u8) mupdf.Error!bool {
    const doc = try openUnlocked(fz, path, password);
    defer mc.pdf_drop_document(fz, doc);
    const pages = try mupdf.call(fz, .pdf_count_pages, .{doc});
    for (0..@intCast(pages)) |i| _ = try mupdf.call(fz, .pdf_lookup_page_obj, .{ doc, @as(c_int, @intCast(i)) });
    return mc.pdf_was_repaired(fz, doc) != 0;
}

/// What `rewrite` changes in a PDF before writing it
pub const Rewrite = struct {
    /// Images rewritten so; null to keep them
    images: ?*mc.pdf_image_rewriter_options = null,
    subset_fonts: bool = false,
    /// Every color turned gray, as `mutool recolor -c gray`
    grayscale: bool = false,
    /// Annotations drawn into the pages' content, as `mutool bake`
    bake_annots: bool = false,
    /// Form fields drawn into the pages' content
    bake_widgets: bool = false,
    /// Form fields' appearances drawn anew from their values
    redraw_widgets: bool = false,
};

/// Write a copy of the PDF at `src`, changed by `rw`, to `dest` with `write`; `password`
/// unlocks an encrypted one, and must be the owner's to change its encryption. Images and
/// fonts are rewritten in place, and any write renumbers and merges objects, so this works
/// on its own copy of the file, never on an open document.
pub fn rewrite(fz: *Context, src: [*:0]const u8, password: ?[*:0]const u8, dest: [*:0]const u8, rw: Rewrite, write: *const mc.pdf_write_options) mupdf.Error!void {
    const doc = try openUnlocked(fz, src, password);
    defer mc.pdf_drop_document(fz, doc);
    if (write.do_encrypt != mc.PDF_ENCRYPT_KEEP and !unrestricted(fz, doc))
        return mupdf.fail(fz, "The owner password is needed to change the password");

    if (rw.redraw_widgets) try redrawWidgets(fz, doc);
    if (rw.bake_annots or rw.bake_widgets) try mupdf.call(fz, .pdf_bake_document, .{ doc, @as(c_int, @intFromBool(rw.bake_annots)), @as(c_int, @intFromBool(rw.bake_widgets)) });
    if (rw.grayscale) {
        const gray: mc.pdf_recolor_options = .{ .num_comp = 1 };
        const pages = try mupdf.call(fz, .pdf_count_pages, .{doc});
        for (0..@intCast(pages)) |i| try mupdf.call(fz, .pdf_recolor_page, .{ doc, @as(c_int, @intCast(i)), &gray });
        try mupdf.call(fz, .pdf_remove_output_intents, .{doc});
    }
    if (rw.images) |images| try mupdf.call(fz, .pdf_rewrite_images, .{ doc, images });
    if (rw.subset_fonts) try mupdf.call(fz, .pdf_subset_fonts, .{ doc, @as(c_int, 0), null });
    try mupdf.call(fz, .pdf_save_document, .{ doc, dest, write });
}

/// Some programs fill in a form field's value and leave its appearance as it was, which
/// viewers that only draw appearances show blank
fn redrawWidgets(fz: *Context, doc: *Pdf) mupdf.Error!void {
    const pages = try mupdf.call(fz, .pdf_count_pages, .{doc});
    for (0..@intCast(pages)) |i| {
        const page = try mupdf.call(fz, .pdf_load_page, .{ doc, @as(c_int, @intCast(i)) }) orelse continue;
        defer mc.pdf_drop_page(fz, page);
        var w = mc.pdf_first_widget(fz, page);
        while (w) |widget| : (w = mc.pdf_next_widget(fz, widget)) {
            mc.pdf_annot_request_resynthesis(fz, widget);
            try mupdf.call(fz, .pdf_update_annot, .{widget});
        }
    }
}

/// Pages written one at a time with MuPDF's document writers, or for PNG images, a file
/// for each page named after it: MuPDF's writer numbers them by count
pub const Export = struct {
    writer: ?*mc.fz_document_writer = null,
    /// The PNG files' path, a %d in it taking each page's number, from 1
    png_path: ?[:0]u8 = null,
    png_dpi: f32 = 72,

    /// Start writing to `path` as `format` ("png", "text", "docx", "odt", "pdf"…) with the
    /// writer's `options`; for PNG, "resolution=N". Free it with `end` or `abandon`.
    pub fn begin(allocator: Allocator, fz: *Context, path: [:0]const u8, format: [*:0]const u8, options: [*:0]const u8) Error!*Export {
        const ex = try allocator.create(Export);
        errdefer allocator.destroy(ex);
        ex.* = .{};
        if (std.mem.eql(u8, std.mem.span(format), "png")) {
            const opts = std.mem.span(options);
            if (std.mem.indexOf(u8, opts, "resolution=")) |at| {
                const rest = opts[at + "resolution=".len ..];
                const stop = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
                ex.png_dpi = std.fmt.parseFloat(f32, rest[0..stop]) catch 72;
                if (!(ex.png_dpi > 0)) ex.png_dpi = 72;
            }
            ex.png_path = try allocator.dupeSentinel(u8, path, 0);
        } else {
            ex.writer = try mupdf.call(fz, .fz_new_document_writer, .{ path.ptr, format, options });
        }
        return ex;
    }

    /// Write page `index` of `doc`, as it is shown, annotations and all
    pub fn page(ex: *Export, fz: *Context, doc: *mc.fz_document, index: usize) mupdf.Error!void {
        const p = try mupdf.call(fz, .fz_load_page, .{ doc, @as(c_int, @intCast(index)) }) orelse return mupdf.fail(fz, "no such page");
        defer mc.fz_drop_page(fz, p);
        if (ex.png_path) |fmt| {
            var path: [4096]u8 = undefined;
            try mupdf.call(fz, .fz_format_output_path, .{ &path, path.len, fmt.ptr, @as(c_int, @intCast(index + 1)) });
            const s = ex.png_dpi / 72;
            const pix = try mupdf.call(fz, .fz_new_pixmap_from_page, .{ p, mc.fz_scale(s, s), mc.fz_device_rgb(fz), @as(c_int, 0) });
            defer mc.fz_drop_pixmap(fz, pix);
            const dpi: c_int = @intFromFloat(ex.png_dpi);
            mc.fz_set_pixmap_resolution(fz, pix, dpi, dpi);
            return mupdf.call(fz, .fz_save_pixmap_as_png, .{ pix, &path });
        }
        const writer = ex.writer.?;
        const dev = try mupdf.call(fz, .fz_begin_page, .{ writer, try mupdf.call(fz, .fz_bound_page, .{p}) });
        try mupdf.call(fz, .fz_run_page, .{ p, dev, mc.fz_identity, null });
        try mupdf.call(fz, .fz_end_page, .{writer});
    }

    /// Finish writing, and free `ex` even when that fails
    pub fn end(ex: *Export, allocator: Allocator, fz: *Context) mupdf.Error!void {
        defer ex.abandon(allocator, fz);
        if (ex.writer) |w| try mupdf.call(fz, .fz_close_document_writer, .{w});
    }

    /// Stop writing and free `ex`, leaving what was written as it is
    pub fn abandon(ex: *Export, allocator: Allocator, fz: *Context) void {
        if (ex.writer) |w| mc.fz_drop_document_writer(fz, w);
        if (ex.png_path) |p| allocator.free(p);
        allocator.destroy(ex);
    }
};
