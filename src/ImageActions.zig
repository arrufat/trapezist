//! Images in the document: copied or saved from the context menu, or dragged out.
const ImageActions = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("Document.zig");
const ExtractedImage = Document.ExtractedImage;
const Layout = @import("layout.zig");
const Window = @import("Window.zig");
const dialogs = @import("dialogs.zig");
const settings = @import("settings.zig");
const ui = @import("gtk_util.zig");
const cast = ui.cast;

/// The longest side of the picture under the pointer while dragging an image out, in px
const DRAG_ICON_PX: f32 = 160.0;

/// The image under the last right-click, in page points
context: ?Layout.HitResult = null,
/// Extracted for Save Image As, until saved or dropped
pending: ?ExtractedImage = null,

fn window(self: *ImageActions) *Window {
    return @fieldParentPtr("images", self);
}

/// Forget the right-clicked image, and any waiting to be saved
pub fn clear(self: *ImageActions) void {
    self.context = null;
    self.dropPending();
}

fn extractContext(self: *ImageActions) ?ExtractedImage {
    const w = self.window();
    const doc = w.doc orelse return null;
    const at = self.context orelse return null;
    return doc.extractImage(w.allocator, at.page_index, at.x_pt, at.y_pt) catch {
        w.showToast("Couldn't extract the image");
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
        w.showToast("Couldn't read the image");
        return;
    };
    defer c.g_object_unref(texture);
    c.gdk_clipboard_set_texture(c.gtk_widget_get_clipboard(w.canvas), texture);
    w.showToast("Image copied to clipboard");
}

/// Ask where to save the image under the right-click, named after the document and page,
/// in the format it is extracted in
pub fn saveContext(self: *ImageActions) void {
    const w = self.window();
    const at = self.context orelse return;
    const img = self.extractContext() orelse return;
    self.dropPending();
    self.pending = img;
    var name_buf: [320]u8 = undefined;
    const name_z = fileName(&name_buf, w.session.path, at.page_index, img) catch "image";
    const dialog = dialogs.imageFileDialog("Save Image As", img.format.extension());
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialog, name_z.ptr, ImageActions, self, onSaveChosen);
}

/// "report-page-3.png", after the document `path` and the page
fn fileName(buf: []u8, path: ?[]const u8, page_index: usize, img: ExtractedImage) ![:0]u8 {
    const base = std.Io.Dir.path.basename(path orelse "document.pdf");
    const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
    return std.fmt.bufPrintSentinel(buf, "{s}-page-{d}.{s}", .{ stem, page_index + 1, img.format.extension() }, 0);
}

fn onSaveChosen(self: *ImageActions, dest: [:0]const u8) void {
    const w = self.window();
    const img = self.pending orelse return;
    defer self.dropPending();
    var err: ?*c.GError = null;
    if (c.g_file_set_contents(dest.ptr, img.bytes.ptr, @intCast(img.bytes.len), &err) == 0) {
        if (err) |e| c.g_error_free(e);
        w.showToast("Couldn't save the image");
        return;
    }
    w.showToast("Image saved");
}

fn dropPending(self: *ImageActions) void {
    if (self.pending) |img| self.window().allocator.free(img.bytes);
    self.pending = null;
}

/// A drag from an image starts dragging it out, as a file written to the cache folder as
/// extracted (an embedded JPEG stays one). Only as a file, unless the preferences say
/// otherwise: offered image data, Files and others turn into a texture and save as PNG.
/// Text and annotations under the pointer keep their own drags (a scanned page's text
/// layer covers its image), as does an annotation being moved, resized or turned: the
/// page's drag gesture began it from the press, before this drag gets asked.
pub fn onDragPrepare(source: *c.GtkDragSource, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) ?*c.GdkContentProvider {
    const w: *Window = cast(*Window, userdata orelse return null);
    if (w.annots.tool != .select or w.annots.transforming() or w.textAtViewport(x, y)) return null;
    if (w.annots.annotAtViewport(x, y, false) != null) return null;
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
        // Without a file, the bytes as extracted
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

/// The picture under the pointer while dragging: the image, scaled down to fit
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

/// Write a dragged image to the cache folder, named as Save Image As would name it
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
