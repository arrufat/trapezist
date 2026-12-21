//! Context-menu and document actions for images/areas, tables, form data (FDF/XFDF), and bookmarks.
const ContextActions = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const ExtractedImage = Document.ExtractedImage;
const Layout = @import("core").Layout;
const PointPt = @import("core").geometry.PointPt;
const bookmarks = @import("core").bookmarks;
const Window = @import("../Window.zig");
const dialogs = @import("../dialogs.zig");
const menus = @import("../menus.zig");
const settings = @import("../settings.zig");
const draw = @import("../draw.zig");
const keymap = @import("../keymap.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

const DRAG_ICON_PX: f32 = 160.0;
const AREA_MIN_DPI: f64 = 150;
const AREA_MAX_PX: f64 = 6000;

/// Image hit at the last context click.
image_hit: ?Layout.HitResult = null,
/// Extracted image held until Save Image As completes or clears.
image_pending: ?ExtractedImage = null,
/// Block-selected area at the last context click.
area: ?struct { page: usize, box: Document.SelectionRect } = null,

/// Table found at the last context click (points into `table_boxed` or `table_ruled`).
table_hit: ?*const Document.Table = null,
table_page: usize = 0,
table_boxed: ?Document.Table = null,
table_ruled: []Document.Table = &.{},
table_ruled_on: ?struct { page: usize, changes: u64 } = null,

/// Bookmark index targeted by outline menu or keyboard shortcut.
bookmark_index: usize = 0,
/// Target position of a bookmark awaiting its name prompt.
bookmark_adding: ?struct { page: usize, y_pt: f32 } = null,

pub fn clearTransient(self: *ContextActions, allocator: std.mem.Allocator) void {
    self.image_hit = null;
    self.area = null;
    self.dropPendingImage(allocator);
    self.clearTable(allocator);
}

pub fn forgetAll(self: *ContextActions, allocator: std.mem.Allocator) void {
    self.clearTransient(allocator);
    self.forgetTables(allocator);
    self.bookmark_adding = null;
}

// ---- Images & Areas ----

fn renderArea(self: *const ContextActions, w: *Window) ?draw.Texture {
    const doc = w.doc orelse return null;
    const area = self.area orelse return null;
    const b = area.box;
    const sf: f64 = @floatFromInt(@max(1, c.gtk_widget_get_scale_factor(w.canvas)));
    const longest: f64 = @max(b.x1 - b.x0, b.y1 - b.y0);
    const scale = @min(@max(w.layout.pxPerPt() * sf, AREA_MIN_DPI / 72), AREA_MAX_PX / longest);
    const pix = doc.renderArea(area.page, b, @floatCast(scale)) orelse return null;
    return draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, false, &Document.freeSamples);
}

pub fn copyArea(self: *const ContextActions, w: *Window) void {
    const texture = self.renderArea(w) orelse return w.showToast(tr("Couldn't copy the area"));
    defer draw.unref(texture);
    c.gdk_clipboard_set_texture(c.gtk_widget_get_clipboard(w.canvas), texture);
    w.showToast(tr("Image copied"));
}

pub fn saveArea(self: *const ContextActions, w: *Window) void {
    const area = self.area orelse return;
    var name_buf: [320]u8 = undefined;
    const stem = std.Io.Dir.path.stem(w.tab.session.path orelse "document.pdf");
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}-page-{d}-area.png", .{ stem, area.page + 1 }, 0) catch "area.png";
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Save Area as Image"), .png), name.ptr, Window, w, onSaveAreaChosen);
}

fn onSaveAreaChosen(w: *Window, dest: [:0]const u8) void {
    const texture = w.context.renderArea(w) orelse return w.showToast(tr("Couldn't save the area"));
    defer draw.unref(texture);
    if (c.gdk_texture_save_to_png(texture, dest.ptr) == 0) return w.showToast(tr("Couldn't save the area"));
    w.showToast(tr("Image saved"));
}

fn extractImage(self: *const ContextActions, w: *Window) ?ExtractedImage {
    const doc = w.doc orelse return null;
    const at = self.image_hit orelse return null;
    return doc.extractImage(w.allocator, at.page_index, at.x_pt, at.y_pt) catch {
        w.showToast(tr("Couldn't extract the image"));
        return null;
    };
}

pub fn copyImage(self: *const ContextActions, w: *Window) void {
    const img = self.extractImage(w) orelse return;
    defer w.allocator.free(img.bytes);
    const bytes = c.g_bytes_new(img.bytes.ptr, img.bytes.len);
    defer c.g_bytes_unref(bytes);
    const texture = c.gdk_texture_new_from_bytes(bytes, null) orelse {
        w.showToast(tr("Couldn't read the image"));
        return;
    };
    defer c.g_object_unref(texture);
    c.gdk_clipboard_set_texture(c.gtk_widget_get_clipboard(w.canvas), texture);
    w.showToast(tr("Image copied"));
}

pub fn saveImage(self: *ContextActions, w: *Window) void {
    const at = self.image_hit orelse return;
    const img = self.extractImage(w) orelse return;
    self.dropPendingImage(w.allocator);
    self.image_pending = img;
    var name_buf: [320]u8 = undefined;
    const name_z = imageFileName(&name_buf, w.tab.session.path, at.page_index, img) catch "image";
    const dialog = dialogs.fileDialog(tr("Save Image As"), switch (img.format) {
        .png => .png,
        .jpeg => .jpeg,
    });
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialog, name_z.ptr, Window, w, onSaveImageChosen);
}

fn imageFileName(buf: []u8, path: ?[]const u8, page_index: usize, img: ExtractedImage) ![:0]u8 {
    const stem = std.Io.Dir.path.stem(path orelse "document.pdf");
    return std.fmt.bufPrintSentinel(buf, "{s}-page-{d}.{s}", .{ stem, page_index + 1, img.format.extension() }, 0);
}

fn onSaveImageChosen(w: *Window, dest: [:0]const u8) void {
    const img = w.context.image_pending orelse return;
    defer w.context.dropPendingImage(w.allocator);
    w.showToast(if (ui.writeFile(w.io, dest, img.bytes)) tr("Image saved") else tr("Couldn't save the image"));
}

fn dropPendingImage(self: *ContextActions, allocator: std.mem.Allocator) void {
    if (self.image_pending) |img| allocator.free(img.bytes);
    self.image_pending = null;
}

/// GtkDragSource "prepare" handler exporting a page image as a cached file (and optional bytes).
pub fn onImageDragPrepare(source: *c.GtkDragSource, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) ?*c.GdkContentProvider {
    const w: *Window = cast(*Window, userdata orelse return null);
    if (w.annotator.tool != .select) return null;
    const hit = w.imageAtViewport(x, y) orelse return null;
    const doc = w.doc orelse return null;
    const img = doc.extractImage(w.allocator, hit.page_index, hit.x_pt, hit.y_pt) catch return null;
    defer w.allocator.free(img.bytes);

    const bytes = c.g_bytes_new(img.bytes.ptr, img.bytes.len);
    defer c.g_bytes_unref(bytes);
    const texture = c.gdk_texture_new_from_bytes(bytes, null) orelse return null;
    defer c.g_object_unref(texture);
    setDragIcon(source, texture);

    const mime: [*:0]const u8 = if (img.format == .jpeg) "image/jpeg" else "image/png";
    const file = writeDragFile(w.io, w.tab.session.path, img, hit.page_index) orelse {
        return c.gdk_content_provider_new_for_bytes(mime, bytes);
    };
    defer c.g_object_unref(file);
    var files = [_]*c.GFile{file};
    const list = c.gdk_file_list_new_from_array(@ptrCast(&files), 1);
    defer c.g_boxed_free(c.gdk_file_list_get_type(), list);
    const file_provider = c.gdk_content_provider_new_typed(c.gdk_file_list_get_type(), list).?;
    if (!settings.current.drag_image_data) return file_provider;
    var providers = [_]*c.GdkContentProvider{ file_provider, c.gdk_content_provider_new_for_bytes(mime, bytes).? };
    return c.gdk_content_provider_new_union(@ptrCast(&providers), providers.len);
}

fn setDragIcon(source: *c.GtkDragSource, texture: *c.GdkTexture) void {
    const tw: f32 = @floatFromInt(c.gdk_texture_get_width(texture));
    const th: f32 = @floatFromInt(c.gdk_texture_get_height(texture));
    const scale = @min(1.0, DRAG_ICON_PX / @max(tw, th));
    const w = @max(1.0, tw * scale);
    const h = @max(1.0, th * scale);
    const snap = c.gtk_snapshot_new();
    const bounds: c.graphene_rect_t = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = h } };
    c.gtk_snapshot_append_texture(snap, texture, &bounds);
    const size: c.graphene_size_t = .{ .width = w, .height = h };
    const paintable = c.gtk_snapshot_free_to_paintable(snap, &size) orelse return;
    defer c.g_object_unref(paintable);
    c.gtk_drag_source_set_icon(source, paintable, @intFromFloat(w / 2), @intFromFloat(h / 2));
}

fn writeDragFile(io: std.Io, doc_path: ?[]const u8, img: ExtractedImage, page_index: usize) ?*c.GFile {
    var name_buf: [320]u8 = undefined;
    const name = imageFileName(&name_buf, doc_path, page_index, img) catch return null;
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = ui.paths.images(&dir_buf) orelse return null;
    if (!ui.makeDir(io, dir)) return null;
    var file_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&file_buf, "{s}/{s}", .{ dir, name }, 0) catch return null;
    if (!ui.writeFile(io, path, img.bytes)) return null;
    return c.g_file_new_for_path(path.ptr);
}

// ---- Tables ----

fn clearTable(self: *ContextActions, allocator: std.mem.Allocator) void {
    if (self.table_boxed) |t| t.deinit(allocator);
    self.table_boxed = null;
    self.table_hit = null;
}

fn forgetTables(self: *ContextActions, allocator: std.mem.Allocator) void {
    self.clearTable(allocator);
    Document.Table.freeAll(allocator, self.table_ruled);
    self.table_ruled = &.{};
    self.table_ruled_on = null;
}

fn ruledTablesOn(self: *ContextActions, allocator: std.mem.Allocator, doc: *Document, page: usize) []const Document.Table {
    if (self.table_ruled_on) |on| if (on.page == page and on.changes == doc.content_changes) return self.table_ruled;
    self.forgetTables(allocator);
    self.table_ruled = doc.tablesOn(allocator, page) catch return &.{};
    self.table_ruled_on = .{ .page = page, .changes = doc.content_changes };
    return self.table_ruled;
}

/// Detect a table at `at` on `page` (within block-selection `box` if present, else a ruled table).
pub fn findTable(self: *ContextActions, allocator: std.mem.Allocator, doc: *Document, page: usize, at: PointPt, box: ?Document.SelectionRect) void {
    self.clearTable(allocator);
    self.table_page = page;
    if (box) |b| if (b.contains(at.x, at.y, 0)) {
        self.table_boxed = doc.tableIn(allocator, page, b) catch null;
        if (self.table_boxed) |*t| {
            self.table_hit = t;
            return;
        }
    };
    for (self.ruledTablesOn(allocator, doc, page)) |*t| if (t.contains(at.x, at.y)) {
        self.table_hit = t;
        return;
    };
}

pub fn copyTable(self: *const ContextActions, w: *Window) void {
    const table = self.table_hit orelse return;
    const a = w.allocator;
    const text = table.tsv(a) catch return w.showToast(tr("Couldn't copy the table"));
    defer a.free(text);
    const html = table.html(a) catch return w.showToast(tr("Couldn't copy the table"));
    defer a.free(html);
    var providers: [2]*c.GdkContentProvider = undefined;
    for ([_][:0]const u8{ html, text }, [_][*:0]const u8{ "text/html", "text/plain;charset=utf-8" }, &providers) |data, mime, *p| {
        const bytes = c.g_bytes_new(data.ptr, data.len);
        defer c.g_bytes_unref(bytes);
        p.* = c.gdk_content_provider_new_for_bytes(mime, bytes).?;
    }
    const content = c.gdk_content_provider_new_union(@ptrCast(&providers), providers.len);
    defer c.g_object_unref(content);
    _ = c.gdk_clipboard_set_content(c.gtk_widget_get_clipboard(w.canvas), content);
    w.showToast(tr("Table copied"));
}

pub fn saveTable(self: *const ContextActions, w: *Window) void {
    if (self.table_hit == null) return;
    var name_buf: [320]u8 = undefined;
    const stem = std.Io.Dir.path.stem(w.tab.session.path orelse "document.pdf");
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}-page-{d}-table.csv", .{ stem, self.table_page + 1 }, 0) catch "table.csv";
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Save Table as CSV"), .csv), name.ptr, Window, w, onSaveTableChosen);
}

fn onSaveTableChosen(w: *Window, dest: [:0]const u8) void {
    if (dest.len == 0) return;
    const table = w.context.table_hit orelse return;
    const csv = table.csv(w.allocator) catch return w.showToast(tr("Couldn't save the table"));
    defer w.allocator.free(csv);
    w.showToast(if (ui.writeFile(w.io, dest, csv)) tr("Table saved") else tr("Couldn't save the table"));
}

// ---- Form Data ----

pub fn exportFormData(w: *Window) void {
    w.annotator.finishPending();
    var name_buf: [320]u8 = undefined;
    const stem = std.Io.Dir.path.stem(w.tab.session.path orelse "form.pdf");
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}.fdf", .{stem}, 0) catch "form.fdf";
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Export Form Data"), .form_data), name.ptr, Window, w, onFormExportChosen);
}

fn onFormExportChosen(w: *Window, dest: [:0]const u8) void {
    const doc = w.doc orelse return;
    const ext = std.Io.Dir.path.extension(dest);
    const format: Document.FormData.Format = if (std.ascii.eqlIgnoreCase(ext, ".xfdf")) .xfdf else .fdf;
    const pdf_name = std.Io.Dir.path.basename(w.tab.session.path orelse "");
    const bytes = doc.exportFormData(w.allocator, format, pdf_name) catch return w.showDocError(tr("Couldn't export the form data"));
    defer w.allocator.free(bytes);
    w.showToast(if (ui.writeFile(w.io, dest, bytes)) tr("Form data exported") else tr("Couldn't export the form data"));
}

pub fn importFormData(w: *Window) void {
    w.annotator.finishPending();
    dialogs.showOpenDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Import Form Data"), .form_data), Window, w, onFormImportChosen);
}

fn onFormImportChosen(w: *Window, path: [:0]const u8) void {
    const doc = w.doc orelse return;
    const contents = ui.readFile(w.allocator, w.io, path, .limited(64 << 20)) orelse return w.showToast(tr("Couldn't read the file"));
    defer w.allocator.free(contents);
    const got = doc.importFormData(contents) catch return w.showDocError(tr("Couldn't import the form data"));
    if (got.filled == 0) return w.showToast(tr("No values in the file match this form's fields"));
    var buf: [160]u8 = undefined;
    const n: c_int = @intCast(got.filled);
    const msg = if (got.skipped == 0)
        i18n.print(&buf, i18n.trn("Filled %d field", "Filled %d fields", got.filled), .{n})
    else
        i18n.print(&buf, i18n.trn("Filled %d field; some values match no field in this form", "Filled %d fields; some values match no field in this form", got.filled), .{n});
    w.showToast(msg.ptr);
}

// ---- Bookmarks ----

fn pdfDoc(w: *Window) ?*Document {
    const doc = w.doc orelse return null;
    return if (doc.isPdf()) doc else null;
}

pub fn addBookmark(self: *ContextActions, w: *Window, page: usize, y_pt: f32) void {
    if (pdfDoc(w) == null) return;
    self.bookmark_adding = .{ .page = page, .y_pt = y_pt };
    var page_buf: [24]u8 = undefined;
    var name_buf: [128]u8 = undefined;
    // Translators: a new bookmark's name, with the page's number or printed label
    const name = i18n.print(&name_buf, tr("Page %s"), .{ui.pageLabel(w.doc, page, &page_buf).ptr});
    dialogs.promptText(cast(*c.GtkWidget, w.window), tr("Add Bookmark"), tr("_Add"), name.ptr, Window, w, onBookmarkAdded);
}

pub fn addBookmarkAtView(self: *ContextActions, w: *Window) void {
    const page = w.currentPage();
    const hit = w.hitTestViewport(w.layout.viewport_width / 2.0, 1.0);
    const y_pt: f32 = if (hit) |h| (if (h.page_index == page) @floatCast(h.y_pt) else 0) else 0;
    self.addBookmark(w, page, @max(0, y_pt));
}

fn onBookmarkAdded(w: *Window, title: [:0]const u8) void {
    const at = w.context.bookmark_adding orelse return;
    w.context.bookmark_adding = null;
    const doc = pdfDoc(w) orelse return;
    const i = doc.addBookmark(title, at.page, at.y_pt) catch return w.showDocError(tr("Couldn't edit the bookmarks"));
    w.sidebar.selectOutline(i);
}

pub fn renameBookmark(self: *ContextActions, w: *Window, index: usize) void {
    const doc = pdfDoc(w) orelse return;
    const items = doc.getOutline();
    if (index >= items.len) return;
    self.bookmark_index = index;
    dialogs.promptText(cast(*c.GtkWidget, w.window), tr("Rename Bookmark"), tr("_Rename"), items[index].title.ptr, Window, w, onBookmarkRenamed);
}

fn onBookmarkRenamed(w: *Window, title: [:0]const u8) void {
    w.context.editBookmark(w, w.context.bookmark_index, .{ .rename = title });
}

pub fn editBookmark(_: *ContextActions, w: *Window, index: usize, e: bookmarks.Edit) void {
    const doc = pdfDoc(w) orelse return;
    const i = doc.editBookmark(index, e) catch return w.showDocError(tr("Couldn't edit the bookmarks"));
    w.sidebar.selectOutline(i orelse return);
}

pub fn runBookmarkAction(self: *ContextActions, w: *Window, action: keymap.Action) void {
    switch (action) {
        .rename_bookmark => self.renameBookmark(w, self.bookmark_index),
        .move_bookmark_up => self.editBookmark(w, self.bookmark_index, .move_up),
        .move_bookmark_down => self.editBookmark(w, self.bookmark_index, .move_down),
        .indent_bookmark => self.editBookmark(w, self.bookmark_index, .indent),
        .outdent_bookmark => self.editBookmark(w, self.bookmark_index, .outdent),
        .delete_bookmark => self.editBookmark(w, self.bookmark_index, .remove),
        else => {},
    }
}

pub fn showBookmarkMenu(self: *ContextActions, w: *Window, index: usize, list: *c.GtkWidget, x: f64, y: f64) void {
    const doc = pdfDoc(w) orelse return;
    const items = doc.getOutline();
    self.bookmark_index = index;
    menus.showBookmarkContextMenu(w.window, list, w.sidebar.root, x, y, .{
        .up = bookmarks.can(items, index, .move_up),
        .down = bookmarks.can(items, index, .move_down),
        .indent = bookmarks.can(items, index, .indent),
        .outdent = bookmarks.can(items, index, .outdent),
    });
}
