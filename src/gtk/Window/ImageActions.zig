//! Copy, save or drag out document images, or an area of a page as one
const ImageActions = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const ExtractedImage = Document.ExtractedImage;
const Layout = @import("core").Layout;
const Window = @import("../Window.zig");
const dialogs = @import("../dialogs.zig");
const settings = @import("../settings.zig");
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// Longest side of the drag icon, in px
const DRAG_ICON_PX: f32 = 160.0;

/// Image under the last right-click, in page points
context: ?Layout.HitResult = null,
/// Extracted for Save Image As, until saved or dropped
pending: ?ExtractedImage = null,
/// The selected box under the last right-click, in page points
area: ?struct { page: usize, box: Document.SelectionRect } = null,

/// Areas are copied as sharp as shown, but no less than this
const AREA_MIN_DPI: f64 = 150;
/// Nor larger than this on their longest side, in px
const AREA_MAX_PX: f64 = 6000;

fn window(self: *ImageActions) *Window {
    return @fieldParentPtr("images", self);
}

/// Forget the right-clicked image and any pending save
pub fn clear(self: *ImageActions) void {
    self.context = null;
    self.area = null;
    self.dropPending();
}

/// The right-clicked area as drawn, annotations and all
fn renderArea(self: *ImageActions) ?draw.Texture {
    const w = self.window();
    const doc = w.doc orelse return null;
    const area = self.area orelse return null;
    const b = area.box;
    const sf: f64 = @floatFromInt(@max(1, c.gtk_widget_get_scale_factor(w.canvas)));
    const longest: f64 = @max(b.x1 - b.x0, b.y1 - b.y0);
    const scale = @min(@max(w.layout.pxPerPt() * sf, AREA_MIN_DPI / 72), AREA_MAX_PX / longest);
    const pix = doc.renderArea(area.page, b, @floatCast(scale)) orelse return null;
    // The texture's bytes free the samples, even if it fails
    return draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, false, &Document.freeSamples);
}

pub fn copyArea(self: *ImageActions) void {
    const w = self.window();
    const texture = self.renderArea() orelse return w.showToast(tr("Couldn't copy the area"));
    defer draw.unref(texture);
    c.gdk_clipboard_set_texture(c.gtk_widget_get_clipboard(w.canvas), texture);
    w.showToast(tr("Image copied"));
}

/// Ask where to save the right-clicked area as PNG, named after document and page
pub fn saveArea(self: *ImageActions) void {
    const w = self.window();
    const area = self.area orelse return;
    var name_buf: [320]u8 = undefined;
    const stem = std.Io.Dir.path.stem(w.session.path orelse "document.pdf");
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}-page-{d}-area.png", .{ stem, area.page + 1 }, 0) catch "area.png";
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Save Area as Image"), .png), name.ptr, ImageActions, self, onSaveAreaChosen);
}

fn onSaveAreaChosen(self: *ImageActions, dest: [:0]const u8) void {
    const w = self.window();
    const texture = self.renderArea() orelse return w.showToast(tr("Couldn't save the area"));
    defer draw.unref(texture);
    if (c.gdk_texture_save_to_png(texture, dest.ptr) == 0) return w.showToast(tr("Couldn't save the area"));
    w.showToast(tr("Image saved"));
}

fn extractContext(self: *ImageActions) ?ExtractedImage {
    const w = self.window();
    const doc = w.doc orelse return null;
    const at = self.context orelse return null;
    return doc.extractImage(w.allocator, at.page_index, at.x_pt, at.y_pt) catch {
        w.showToast(tr("Couldn't extract the image"));
        return null;
    };
}

pub fn copyContext(self: *ImageActions) void {
    const w = self.window();
    const img = self.extractContext() orelse return;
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

/// Ask where to save the right-clicked image, named after document and page, in its
/// extracted format
pub fn saveContext(self: *ImageActions) void {
    const w = self.window();
    const at = self.context orelse return;
    const img = self.extractContext() orelse return;
    self.dropPending();
    self.pending = img;
    var name_buf: [320]u8 = undefined;
    const name_z = fileName(&name_buf, w.session.path, at.page_index, img) catch "image";
    const dialog = dialogs.fileDialog(tr("Save Image As"), switch (img.format) {
        .png => .png,
        .jpeg => .jpeg,
    });
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialog, name_z.ptr, ImageActions, self, onSaveChosen);
}

/// "report-page-3.png", after the document `path` and the page
fn fileName(buf: []u8, path: ?[]const u8, page_index: usize, img: ExtractedImage) ![:0]u8 {
    const stem = std.Io.Dir.path.stem(path orelse "document.pdf");
    return std.fmt.bufPrintSentinel(buf, "{s}-page-{d}.{s}", .{ stem, page_index + 1, img.format.extension() }, 0);
}

fn onSaveChosen(self: *ImageActions, dest: [:0]const u8) void {
    const w = self.window();
    const img = self.pending orelse return;
    defer self.dropPending();
    var err: ?*c.GError = null;
    if (c.g_file_set_contents(dest.ptr, img.bytes.ptr, @intCast(img.bytes.len), &err) == 0) {
        if (err) |e| c.g_error_free(e);
        w.showToast(tr("Couldn't save the image"));
        return;
    }
    w.showToast(tr("Image saved"));
}

fn dropPending(self: *ImageActions) void {
    if (self.pending) |img| self.window().allocator.free(img.bytes);
    self.pending = null;
}

/// Drag an image out as a file in the cache folder, as extracted (JPEG stays JPEG). Image
/// data is offered only if the preferences allow: Files and others save it as PNG. Never
/// from a press the page's own drags claimed (see `Window.onSelectDragBegin`)
pub fn onDragPrepare(source: *c.GtkDragSource, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) ?*c.GdkContentProvider {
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
    const file = writeDragFile(w.session.path, img, hit.page_index) orelse {
        // No file: offer the extracted bytes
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

/// Drag icon: the image scaled down to fit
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

/// Write a dragged image to the cache folder, named as Save Image As would
fn writeDragFile(doc_path: ?[]const u8, img: ExtractedImage, page_index: usize) ?*c.GFile {
    var name_buf: [320]u8 = undefined;
    const name = fileName(&name_buf, doc_path, page_index, img) catch return null;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.mem.printSentinel(&path_buf, "{s}/trapezist/images", .{std.mem.span(c.g_get_user_cache_dir())}, 0) catch return null;
    if (c.g_mkdir_with_parents(dir.ptr, 0o700) != 0) return null;
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.mem.printSentinel(&file_buf, "{s}/{s}", .{ dir, name }, 0) catch return null;
    if (c.g_file_set_contents(path.ptr, img.bytes.ptr, @intCast(img.bytes.len), null) == 0) return null;
    return c.g_file_new_for_path(path.ptr);
}
