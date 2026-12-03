const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mc = @import("mupdf_c");
const layout = @import("layout.zig");

pub const MAX_CACHED_DISPLAY_LISTS: usize = 32;

pub const RenderedPixmap = struct {
    samples: [*]u8,
    len: usize,
    width: i32,
    height: i32,
    stride: i32,

    pub fn deinit(self: RenderedPixmap) void {
        mc.tpz_samples_free(self.samples);
    }
};

pub const OutlineItem = struct {
    title: [:0]u8,
    page: ?usize,
    y_pt: f32,
    depth: u32,
};

pub const LinkTarget = union(enum) {
    internal: struct {
        page: usize,
        y_pt: f32,
    },
    external: [:0]u8,
};

pub const PageLink = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    target: LinkTarget,

    pub fn contains(self: PageLink, x_pt: f32, y_pt: f32) bool {
        return x_pt >= self.x0 and x_pt <= self.x1 and y_pt >= self.y0 and y_pt <= self.y1;
    }
};

pub const SearchMatch = struct {
    page_index: usize,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
};

pub const SelectionRect = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
};

pub const AnnotType = enum {
    other,
    highlight,
    free_text,
    ink,
    widget,
};

pub const WidgetType = enum {
    none,
    text,
    checkbox,
    radiobutton,
    other,
};

pub const PageAnnot = struct {
    obj_num: i32,
    annot_type: AnnotType,
    widget_type: WidgetType,
    is_readonly: bool,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    color: [3]f32,
    opacity: f32,
    border_width: f32,
    font_size: f32,
    font_name: [16]u8 = @splat(0),
    contents: ?[:0]u8,

    pub fn contains(self: PageAnnot, x_pt: f32, y_pt: f32, pad: f32) bool {
        return x_pt >= self.x0 - pad and x_pt <= self.x1 + pad and y_pt >= self.y0 - pad and y_pt <= self.y1 + pad;
    }
};

pub fn freePageAnnots(allocator: Allocator, annots: []PageAnnot) void {
    for (annots) |a| {
        if (a.contents) |s| allocator.free(s);
    }
    if (annots.len > 0) allocator.free(annots);
}

const DisplayListEntry = struct {
    page_index: usize,
    dl: *mc.TpzDisplayList,
    last_used: u64,
};

/// Thread-safe PDF document handle wrapping libmupdf via mupdf_shim.
pub const Document = struct {
    allocator: Allocator,
    io: Io,
    root_ctx: *mc.TpzContext,
    doc: *mc.TpzDoc,
    page_sizes: []layout.PageSizePt,
    outline: ?[]OutlineItem = null,
    page_links: []?[]PageLink,

    dl_mutex: Io.Mutex = .init,
    dl_cache: std.ArrayList(DisplayListEntry) = .empty,
    dl_tick: u64 = 0,

    pub const OpenError = error{
        ContextInitFailed,
        NeedsPassword,
        OpenFailed,
        PageSizeFailed,
        OutOfMemory,
    };

    pub fn open(
        allocator: Allocator,
        io: Io,
        path_z: [:0]const u8,
        password_z: ?[:0]const u8,
        err_buf: []u8,
    ) OpenError!*Document {
        const root_ctx = mc.tpz_context_new(256 * 1024 * 1024) orelse return error.ContextInitFailed;
        errdefer mc.tpz_context_free(root_ctx);

        var needs_pw: c_int = 0;
        const c_doc = mc.tpz_doc_open(
            root_ctx,
            path_z.ptr,
            if (password_z) |pw| pw.ptr else null,
            &needs_pw,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        ) orelse {
            if (needs_pw != 0) return error.NeedsPassword;
            return error.OpenFailed;
        };
        errdefer mc.tpz_doc_close(root_ctx, c_doc);

        const count_i = mc.tpz_doc_page_count(c_doc);
        const count: usize = if (count_i > 0) @intCast(count_i) else 0;

        const widths = try allocator.alloc(f32, count);
        defer allocator.free(widths);
        const heights = try allocator.alloc(f32, count);
        defer allocator.free(heights);

        if (count > 0) {
            const rc = mc.tpz_doc_load_page_sizes(
                root_ctx,
                c_doc,
                widths.ptr,
                heights.ptr,
                count_i,
                if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
                err_buf.len,
            );
            if (rc != 0) return error.PageSizeFailed;
        }

        const page_sizes = try allocator.alloc(layout.PageSizePt, count);
        errdefer allocator.free(page_sizes);
        for (0..count) |i| {
            page_sizes[i] = .{ .width = widths[i], .height = heights[i] };
        }

        const page_links = try allocator.alloc(?[]PageLink, count);
        errdefer allocator.free(page_links);
        @memset(page_links, null);

        const self = try allocator.create(Document);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .root_ctx = root_ctx,
            .doc = c_doc,
            .page_sizes = page_sizes,
            .page_links = page_links,
        };
        return self;
    }

    pub fn deinit(self: *Document) void {
        if (self.outline) |items| {
            for (items) |it| self.allocator.free(it.title);
            self.allocator.free(items);
        }
        for (self.page_links) |maybe_links| {
            if (maybe_links) |links| {
                for (links) |lnk| {
                    switch (lnk.target) {
                        .external => |uri| self.allocator.free(uri),
                        .internal => {},
                    }
                }
                self.allocator.free(links);
            }
        }
        self.allocator.free(self.page_links);
        for (self.dl_cache.items) |entry| {
            mc.tpz_display_list_drop(self.root_ctx, entry.dl);
        }
        self.dl_cache.deinit(self.allocator);
        self.allocator.free(self.page_sizes);
        mc.tpz_doc_close(self.root_ctx, self.doc);
        mc.tpz_context_free(self.root_ctx);
        self.allocator.destroy(self);
    }

    /// Load and cache the document's Table of Contents (main thread).
    pub fn getOutline(self: *Document) []const OutlineItem {
        if (self.outline) |cached| return cached;

        var c_list: mc.TpzOutlineList = .{};
        if (mc.tpz_doc_load_outline(self.root_ctx, self.doc, &c_list) != 0) {
            self.outline = &.{};
            return &.{};
        }
        defer mc.tpz_outline_free(&c_list);

        if (c_list.count == 0 or c_list.items == null) {
            self.outline = &.{};
            return &.{};
        }

        var items: std.ArrayList(OutlineItem) = .empty;
        for (0..c_list.count) |i| {
            const raw = c_list.items[i];
            const src = if (raw.title != null) std.mem.span(raw.title) else "";
            const dup = self.allocator.allocSentinel(u8, src.len, 0) catch continue;
            @memcpy(dup, src);
            items.append(self.allocator, .{
                .title = dup,
                .page = if (raw.page >= 0) @intCast(raw.page) else null,
                .y_pt = raw.y_pt,
                .depth = if (raw.depth >= 0) @intCast(raw.depth) else 0,
            }) catch {
                self.allocator.free(dup);
            };
        }

        self.outline = items.toOwnedSlice(self.allocator) catch &.{};
        return self.outline.?;
    }

    /// Lazily load and cache interactive links for `page_index` (main thread).
    pub fn getPageLinks(self: *Document, page_index: usize) []const PageLink {
        if (page_index >= self.page_links.len) return &.{};
        if (self.page_links[page_index]) |cached| return cached;

        var c_list: mc.TpzLinkList = .{};
        if (mc.tpz_doc_load_page_links(self.root_ctx, self.doc, @intCast(page_index), &c_list) != 0) {
            self.page_links[page_index] = &.{};
            return &.{};
        }
        defer mc.tpz_links_free(&c_list);

        if (c_list.count == 0 or c_list.items == null) {
            self.page_links[page_index] = &.{};
            return &.{};
        }

        var links: std.ArrayList(PageLink) = .empty;
        for (0..c_list.count) |i| {
            const raw = c_list.items[i];
            if (raw.is_external != 0) {
                if (raw.uri == null) continue;
                const src = std.mem.span(raw.uri);
                const dup = self.allocator.allocSentinel(u8, src.len, 0) catch continue;
                @memcpy(dup, src);
                links.append(self.allocator, .{
                    .x0 = raw.x0,
                    .y0 = raw.y0,
                    .x1 = raw.x1,
                    .y1 = raw.y1,
                    .target = .{ .external = dup },
                }) catch {
                    self.allocator.free(dup);
                };
            } else if (raw.target_page >= 0) {
                links.append(self.allocator, .{
                    .x0 = raw.x0,
                    .y0 = raw.y0,
                    .x1 = raw.x1,
                    .y1 = raw.y1,
                    .target = .{ .internal = .{
                        .page = @intCast(raw.target_page),
                        .y_pt = raw.target_y_pt,
                    } },
                }) catch {};
            }
        }

        const owned = links.toOwnedSlice(self.allocator) catch {
            links.deinit(self.allocator);
            return &.{};
        };
        self.page_links[page_index] = owned;
        return owned;
    }

    /// Search every page in the document for `needle_z` (case-insensitive via MuPDF).
    /// Caller owns the returned slice and must free it with `allocator.free`.
    pub fn searchAll(self: *Document, allocator: Allocator, needle_z: [:0]const u8) ![]SearchMatch {
        if (needle_z.len == 0) return &.{};

        var matches: std.ArrayList(SearchMatch) = .empty;
        errdefer matches.deinit(allocator);

        for (0..self.page_sizes.len) |page_idx| {
            var c_rects: mc.TpzRectList = .{};
            if (mc.tpz_doc_search_page(self.root_ctx, self.doc, @intCast(page_idx), needle_z.ptr, &c_rects) != 0) {
                continue;
            }
            defer mc.tpz_rects_free(&c_rects);

            if (c_rects.count == 0 or c_rects.items == null) continue;
            for (0..c_rects.count) |i| {
                const r = c_rects.items[i];
                try matches.append(allocator, .{
                    .page_index = page_idx,
                    .x0 = r.x0,
                    .y0 = r.y0,
                    .x1 = r.x1,
                    .y1 = r.y1,
                });
            }
        }

        return matches.toOwnedSlice(allocator);
    }

    /// Compute highlight rectangles for a text selection on `page_index` (in PDF points).
    /// Caller owns the returned slice and must free it with `allocator.free`.
    pub fn highlightSelection(
        self: *Document,
        allocator: Allocator,
        page_index: usize,
        ax: f32,
        ay: f32,
        bx: f32,
        by: f32,
    ) ![]SelectionRect {
        var c_rects: mc.TpzRectList = .{};
        if (mc.tpz_doc_highlight_selection(
            self.root_ctx,
            self.doc,
            @intCast(page_index),
            ax,
            ay,
            bx,
            by,
            &c_rects,
        ) != 0) {
            return &.{};
        }
        defer mc.tpz_rects_free(&c_rects);

        if (c_rects.count == 0 or c_rects.items == null) return &.{};
        const out = try allocator.alloc(SelectionRect, c_rects.count);
        for (0..c_rects.count) |i| {
            const r = c_rects.items[i];
            out[i] = .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 };
        }
        return out;
    }

    /// Extract UTF-8 text for a selection on `page_index` (in PDF points).
    /// Caller owns the returned sentinel-terminated string and must free it with `allocator.free`.
    pub fn copySelection(
        self: *Document,
        allocator: Allocator,
        page_index: usize,
        ax: f32,
        ay: f32,
        bx: f32,
        by: f32,
    ) !?[:0]u8 {
        const raw = mc.tpz_doc_copy_selection(
            self.root_ctx,
            self.doc,
            @intCast(page_index),
            ax,
            ay,
            bx,
            by,
        ) orelse return null;
        defer mc.tpz_string_free(raw);

        const slice = std.mem.span(raw);
        if (slice.len == 0) return null;
        const dup = try allocator.allocSentinel(u8, slice.len, 0);
        @memcpy(dup, slice);
        return dup;
    }

    pub fn pageCount(self: *const Document) usize {
        return self.page_sizes.len;
    }

    pub fn isPdf(self: *Document) bool {
        return mc.tpz_doc_is_pdf(self.root_ctx, self.doc) != 0;
    }

    pub fn hasUnsavedChanges(self: *Document) bool {
        return mc.tpz_doc_has_unsaved_changes(self.root_ctx, self.doc) != 0;
    }

    pub fn canSaveIncrementally(self: *Document) bool {
        return mc.tpz_doc_can_save_incrementally(self.root_ctx, self.doc) != 0;
    }

    /// Evict cached display list for `page_index` so subsequent renders pick up modified annotations.
    pub fn invalidatePage(self: *Document, page_index: usize) void {
        self.dl_mutex.lockUncancelable(self.io);
        defer self.dl_mutex.unlock(self.io);

        var i: usize = 0;
        while (i < self.dl_cache.items.len) {
            if (self.dl_cache.items[i].page_index == page_index) {
                const removed = self.dl_cache.swapRemove(i);
                mc.tpz_display_list_drop(self.root_ctx, removed.dl);
            } else {
                i += 1;
            }
        }
    }

    /// Evict all cached display lists (e.g. after document-level undo/redo).
    pub fn invalidateAllPages(self: *Document) void {
        self.dl_mutex.lockUncancelable(self.io);
        defer self.dl_mutex.unlock(self.io);

        for (self.dl_cache.items) |entry| {
            mc.tpz_display_list_drop(self.root_ctx, entry.dl);
        }
        self.dl_cache.clearRetainingCapacity();
    }

    pub fn canUndo(self: *Document) bool {
        return mc.tpz_doc_can_undo(self.root_ctx, self.doc) != 0;
    }

    pub fn canRedo(self: *Document) bool {
        return mc.tpz_doc_can_redo(self.root_ctx, self.doc) != 0;
    }

    pub fn undo(self: *Document, err_buf: []u8) !void {
        const rc = mc.tpz_doc_undo(
            self.root_ctx,
            self.doc,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        );
        if (rc != 0) return error.UndoFailed;
        self.invalidateAllPages();
    }

    pub fn redo(self: *Document, err_buf: []u8) !void {
        const rc = mc.tpz_doc_redo(
            self.root_ctx,
            self.doc,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        );
        if (rc != 0) return error.RedoFailed;
        self.invalidateAllPages();
    }

    /// Enumerate annotations and AcroForm widgets on `page_index`.
    /// Caller owns the returned slice and must free it with `freePageAnnots`.
    pub fn listPageAnnots(self: *Document, allocator: Allocator, page_index: usize) ![]PageAnnot {
        var c_list: mc.TpzAnnotList = .{};
        if (mc.tpz_doc_list_page_annots(self.root_ctx, self.doc, @intCast(page_index), &c_list) != 0) {
            return &.{};
        }
        defer mc.tpz_annots_free(&c_list);

        if (c_list.count == 0 or c_list.items == null) return &.{};

        var items: std.ArrayList(PageAnnot) = .empty;
        errdefer {
            for (items.items) |it| {
                if (it.contents) |s| allocator.free(s);
            }
            items.deinit(allocator);
        }

        for (0..c_list.count) |i| {
            const raw = c_list.items[i];
            const atype: AnnotType = switch (raw.type) {
                mc.TPZ_ANNOT_HIGHLIGHT => .highlight,
                mc.TPZ_ANNOT_FREE_TEXT => .free_text,
                mc.TPZ_ANNOT_INK => .ink,
                mc.TPZ_ANNOT_WIDGET => .widget,
                else => .other,
            };
            const wtype: WidgetType = switch (raw.widget_type) {
                mc.TPZ_WIDGET_TEXT => .text,
                mc.TPZ_WIDGET_CHECKBOX => .checkbox,
                mc.TPZ_WIDGET_RADIOBUTTON => .radiobutton,
                mc.TPZ_WIDGET_OTHER => .other,
                else => .none,
            };
            var contents: ?[:0]u8 = null;
            if (raw.contents != null) {
                const span = std.mem.span(raw.contents);
                const dup = try allocator.allocSentinel(u8, span.len, 0);
                @memcpy(dup, span);
                contents = dup;
            }
            try items.append(allocator, .{
                .obj_num = raw.obj_num,
                .annot_type = atype,
                .widget_type = wtype,
                .is_readonly = raw.is_readonly != 0,
                .x0 = raw.rect.x0,
                .y0 = raw.rect.y0,
                .x1 = raw.rect.x1,
                .y1 = raw.rect.y1,
                .color = raw.color,
                .opacity = raw.opacity,
                .border_width = raw.border_width,
                .font_size = raw.font_size,
                .font_name = @bitCast(raw.font_name),
                .contents = contents,
            });
        }
        return items.toOwnedSlice(allocator);
    }

    pub fn addHighlight(
        self: *Document,
        page_index: usize,
        rects: []const SelectionRect,
        rgb: [3]f32,
        opacity: f32,
        err_buf: []u8,
    ) !i32 {
        if (rects.len == 0) return error.InvalidArgument;
        const c_rects = try self.allocator.alloc(mc.TpzRect, rects.len);
        defer self.allocator.free(c_rects);
        for (rects, 0..) |r, i| {
            c_rects[i] = .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 };
        }
        var obj_num: c_int = 0;
        const rc = mc.tpz_doc_add_highlight(
            self.root_ctx,
            self.doc,
            @intCast(page_index),
            c_rects.ptr,
            c_rects.len,
            &rgb,
            opacity,
            &obj_num,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        );
        if (rc != 0) return error.AnnotFailed;
        self.invalidatePage(page_index);
        return obj_num;
    }

    pub fn addFreeText(
        self: *Document,
        page_index: usize,
        rect: SelectionRect,
        text_z: [:0]const u8,
        font_name_z: [:0]const u8,
        font_size: f32,
        rgb: [3]f32,
        err_buf: []u8,
    ) !i32 {
        var obj_num: c_int = 0;
        const rc = mc.tpz_doc_add_freetext(
            self.root_ctx,
            self.doc,
            @intCast(page_index),
            .{ .x0 = rect.x0, .y0 = rect.y0, .x1 = rect.x1, .y1 = rect.y1 },
            text_z.ptr,
            font_name_z.ptr,
            font_size,
            &rgb,
            &obj_num,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        );
        if (rc != 0) return error.AnnotFailed;
        self.invalidatePage(page_index);
        return obj_num;
    }

    pub fn updateFreeText(
        self: *Document,
        page_index: usize,
        obj_num: i32,
        rect: SelectionRect,
        text_z: [:0]const u8,
        font_name_z: [:0]const u8,
        font_size: f32,
        rgb: [3]f32,
        err_buf: []u8,
    ) !void {
        const rc = mc.tpz_doc_update_freetext(
            self.root_ctx,
            self.doc,
            @intCast(page_index),
            obj_num,
            .{ .x0 = rect.x0, .y0 = rect.y0, .x1 = rect.x1, .y1 = rect.y1 },
            text_z.ptr,
            font_name_z.ptr,
            font_size,
            &rgb,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        );
        if (rc != 0) return error.AnnotFailed;
        self.invalidatePage(page_index);
    }

    pub fn addInk(
        self: *Document,
        page_index: usize,
        stroke_counts: []const c_int,
        points: []const layout.PointPt,
        stroke_width: f32,
        rgb: [3]f32,
        opacity: f32,
        err_buf: []u8,
    ) !i32 {
        if (stroke_counts.len == 0 or points.len == 0) return error.InvalidArgument;
        const c_pts = try self.allocator.alloc(mc.TpzPoint, points.len);
        defer self.allocator.free(c_pts);
        for (points, 0..) |p, i| {
            c_pts[i] = .{ .x = p.x, .y = p.y };
        }
        var obj_num: c_int = 0;
        const rc = mc.tpz_doc_add_ink(
            self.root_ctx,
            self.doc,
            @intCast(page_index),
            stroke_counts.ptr,
            @intCast(stroke_counts.len),
            c_pts.ptr,
            stroke_width,
            &rgb,
            opacity,
            &obj_num,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        );
        if (rc != 0) return error.AnnotFailed;
        self.invalidatePage(page_index);
        return obj_num;
    }

    pub fn moveAnnot(
        self: *Document,
        page_index: usize,
        obj_num: i32,
        dx_pt: f32,
        dy_pt: f32,
        err_buf: []u8,
    ) !void {
        const rc = mc.tpz_doc_move_annot(
            self.root_ctx,
            self.doc,
            @intCast(page_index),
            obj_num,
            dx_pt,
            dy_pt,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        );
        if (rc != 0) return error.AnnotFailed;
        self.invalidatePage(page_index);
    }

    pub fn deleteAnnot(
        self: *Document,
        page_index: usize,
        obj_num: i32,
        err_buf: []u8,
    ) !void {
        const rc = mc.tpz_doc_delete_annot(
            self.root_ctx,
            self.doc,
            @intCast(page_index),
            obj_num,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        );
        if (rc != 0) return error.AnnotFailed;
        self.invalidatePage(page_index);
    }

    pub fn toggleWidget(
        self: *Document,
        page_index: usize,
        obj_num: i32,
        err_buf: []u8,
    ) !void {
        const rc = mc.tpz_doc_toggle_widget(
            self.root_ctx,
            self.doc,
            @intCast(page_index),
            obj_num,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        );
        if (rc != 0) return error.AnnotFailed;
        self.invalidatePage(page_index);
    }

    pub fn setTextWidgetValue(
        self: *Document,
        page_index: usize,
        obj_num: i32,
        text_z: [:0]const u8,
        err_buf: []u8,
    ) !void {
        const rc = mc.tpz_doc_set_text_widget_value(
            self.root_ctx,
            self.doc,
            @intCast(page_index),
            obj_num,
            text_z.ptr,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        );
        if (rc != 0) return error.AnnotFailed;
        self.invalidatePage(page_index);
    }

    pub fn save(
        self: *Document,
        dest_path_z: [:0]const u8,
        incremental: bool,
        err_buf: []u8,
    ) !void {
        const rc = mc.tpz_doc_save(
            self.root_ctx,
            self.doc,
            dest_path_z.ptr,
            if (incremental) 1 else 0,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        );
        if (rc != 0) return error.SaveFailed;
    }

    /// Create a per-thread cloned MuPDF context sharing the document's resource store.
    pub fn cloneContext(self: *Document) ?*mc.TpzContext {
        return mc.tpz_context_clone(self.root_ctx);
    }

    pub fn freeContext(ctx: *mc.TpzContext) void {
        mc.tpz_context_free(ctx);
    }

    /// Obtain a retained display list for `page_index` (thread-safe).
    /// Caller must call `dropDisplayList(worker_ctx, dl)` when done.
    pub fn acquireDisplayList(
        self: *Document,
        worker_ctx: *mc.TpzContext,
        page_index: usize,
    ) ?*mc.TpzDisplayList {
        if (page_index >= self.page_sizes.len) return null;

        // 1. Check display list LRU cache
        self.dl_mutex.lockUncancelable(self.io);
        for (self.dl_cache.items) |*entry| {
            if (entry.page_index == page_index) {
                self.dl_tick += 1;
                entry.last_used = self.dl_tick;
                const kept = mc.tpz_display_list_keep(worker_ctx, entry.dl);
                self.dl_mutex.unlock(self.io);
                return kept;
            }
        }
        self.dl_mutex.unlock(self.io);

        // 2. Build display list from document (mupdf_shim locks doc_mutex internally)
        var err_buf: [256]u8 = undefined;
        const created = mc.tpz_doc_new_display_list(
            worker_ctx,
            self.doc,
            @intCast(page_index),
            @ptrCast(&err_buf),
            err_buf.len,
        ) orelse return null;

        // 3. Insert into cache (retaining one ref for the cache, returning one ref to caller)
        self.dl_mutex.lockUncancelable(self.io);
        defer self.dl_mutex.unlock(self.io);

        // Double-check if another worker inserted it concurrently
        for (self.dl_cache.items) |*entry| {
            if (entry.page_index == page_index) {
                self.dl_tick += 1;
                entry.last_used = self.dl_tick;
                // Caller already owns `created`; just return it
                return created;
            }
        }

        if (self.dl_cache.items.len >= MAX_CACHED_DISPLAY_LISTS) {
            var oldest_idx: usize = 0;
            var oldest_tick: u64 = self.dl_cache.items[0].last_used;
            for (self.dl_cache.items[1..], 1..) |entry, i| {
                if (entry.last_used < oldest_tick) {
                    oldest_tick = entry.last_used;
                    oldest_idx = i;
                }
            }
            const evicted = self.dl_cache.swapRemove(oldest_idx);
            mc.tpz_display_list_drop(worker_ctx, evicted.dl);
        }

        self.dl_tick += 1;
        if (mc.tpz_display_list_keep(worker_ctx, created)) |cached_ref| {
            self.dl_cache.append(self.allocator, .{
                .page_index = page_index,
                .dl = cached_ref,
                .last_used = self.dl_tick,
            }) catch {
                mc.tpz_display_list_drop(worker_ctx, cached_ref);
            };
        }

        return created;
    }

    /// Render a single page to an RGBA8888 buffer using `worker_ctx` (thread-safe).
    pub fn renderPage(
        self: *Document,
        worker_ctx: *mc.TpzContext,
        page_index: usize,
        scale: f32,
        rotation_deg: i32,
        recolor_dark: bool,
    ) ?RenderedPixmap {
        const dl = self.acquireDisplayList(worker_ctx, page_index) orelse return null;
        defer mc.tpz_display_list_drop(worker_ctx, dl);

        var pix: mc.TpzPixmap = .{};
        var err_buf: [256]u8 = undefined;
        const rc = mc.tpz_render_display_list(
            worker_ctx,
            dl,
            scale,
            rotation_deg,
            if (recolor_dark) 1 else 0,
            &pix,
            @ptrCast(&err_buf),
            err_buf.len,
        );
        if (rc != 0 or pix.samples == null) return null;

        return .{
            .samples = pix.samples,
            .len = pix.len,
            .width = pix.width,
            .height = pix.height,
            .stride = pix.stride,
        };
    }

    /// Render a single tile sub-rectangle of a page to an RGBA8888 buffer (thread-safe).
    pub fn renderPageTile(
        self: *Document,
        worker_ctx: *mc.TpzContext,
        page_index: usize,
        scale: f32,
        rotation_deg: i32,
        recolor_dark: bool,
        clip_x: i32,
        clip_y: i32,
        clip_w: i32,
        clip_h: i32,
    ) ?RenderedPixmap {
        const dl = self.acquireDisplayList(worker_ctx, page_index) orelse return null;
        defer mc.tpz_display_list_drop(worker_ctx, dl);

        var pix: mc.TpzPixmap = .{};
        var err_buf: [256]u8 = undefined;
        const rc = mc.tpz_render_display_list_tile(
            worker_ctx,
            dl,
            scale,
            rotation_deg,
            if (recolor_dark) 1 else 0,
            clip_x,
            clip_y,
            clip_w,
            clip_h,
            &pix,
            @ptrCast(&err_buf),
            err_buf.len,
        );
        if (rc != 0 or pix.samples == null) return null;

        return .{
            .samples = pix.samples,
            .len = pix.len,
            .width = pix.width,
            .height = pix.height,
            .stride = pix.stride,
        };
    }
};

// ---------------- Headless Smoke Test ----------------

test "mupdf_shim safely handles missing file without aborting" {
    var err_buf: [256]u8 = @splat(0);
    const io = std.Io.Threaded.global_single_threaded.io();
    const res = Document.open(std.testing.allocator, io, "/nonexistent/tpz_test_missing.pdf", null, &err_buf);
    try std.testing.expectError(Document.OpenError.OpenFailed, res);
    // Error message should be populated by fz_caught_message
    const err_msg = std.mem.sliceTo(&err_buf, 0);
    try std.testing.expect(err_msg.len > 0);
}

test "mupdf annotations create, update, move, delete, save and reload" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const src_path = "/tmp/trapezist_annot_test_src.pdf";
    const dst_path = "/tmp/trapezist_annot_test_dst.pdf";

    try std.testing.expectEqual(@as(c_int, 0), mc.tpz_create_blank_pdf(src_path, 1, 612.0, 792.0, @ptrCast(&err_buf), err_buf.len));
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};

    {
        const doc = try Document.open(alloc, io, src_path, null, &err_buf);
        defer doc.deinit();

        try std.testing.expect(doc.isPdf());
        try std.testing.expect(!doc.hasUnsavedChanges());

        // 1. Add FreeText
        const ft_id = try doc.addFreeText(
            0,
            .{ .x0 = 72.0, .y0 = 100.0, .x1 = 260.0, .y1 = 130.0 },
            "Hello Trapezist",
            "TiRo",
            14.0,
            .{ 0.1, 0.1, 0.1 },
            &err_buf,
        );
        try std.testing.expect(ft_id > 0);

        // 2. Add Highlight
        const hl_rects = [_]SelectionRect{.{ .x0 = 72.0, .y0 = 200.0, .x1 = 220.0, .y1 = 216.0 }};
        const hl_id = try doc.addHighlight(0, &hl_rects, .{ 1.0, 0.92, 0.25 }, 0.45, &err_buf);
        try std.testing.expect(hl_id > 0);

        // 3. Add multi-stroke Ink signature
        const counts = [_]c_int{ 3, 2 };
        const pts = [_]layout.PointPt{
            .{ .x = 100.0, .y = 300.0 },
            .{ .x = 140.0, .y = 320.0 },
            .{ .x = 180.0, .y = 305.0 },
            .{ .x = 120.0, .y = 330.0 },
            .{ .x = 160.0, .y = 330.0 },
        };
        const ink_id = try doc.addInk(0, &counts, &pts, 2.0, .{ 0.1, 0.17, 0.36 }, 1.0, &err_buf);
        try std.testing.expect(ink_id > 0);
        try std.testing.expect(doc.hasUnsavedChanges());

        // List all 3 annotations
        const annots = try doc.listPageAnnots(alloc, 0);
        defer freePageAnnots(alloc, annots);
        try std.testing.expectEqual(@as(usize, 3), annots.len);

        // Update FreeText, move Ink, delete Highlight
        try doc.updateFreeText(
            0,
            ft_id,
            .{ .x0 = 72.0, .y0 = 100.0, .x1 = 280.0, .y1 = 130.0 },
            "Updated Text",
            "Cour",
            14.0,
            .{ 0.0, 0.0, 0.8 },
            &err_buf,
        );
        try doc.moveAnnot(0, ink_id, 20.0, 15.0, &err_buf);
        try doc.deleteAnnot(0, hl_id, &err_buf);

        // Verify Undo / Redo restores deleted Highlight and re-applies deletion
        try std.testing.expect(doc.canUndo());
        try std.testing.expect(!doc.canRedo());
        try doc.undo(&err_buf);
        {
            const after_undo = try doc.listPageAnnots(alloc, 0);
            defer freePageAnnots(alloc, after_undo);
            try std.testing.expectEqual(@as(usize, 3), after_undo.len);
        }
        try std.testing.expect(doc.canRedo());
        try doc.redo(&err_buf);
        {
            const after_redo = try doc.listPageAnnots(alloc, 0);
            defer freePageAnnots(alloc, after_redo);
            try std.testing.expectEqual(@as(usize, 2), after_redo.len);
        }

        // Render page to verify MuPDF appearance streams rasterize cleanly
        const pix = doc.renderPage(doc.root_ctx, 0, 1.0, 0, false).?;
        defer pix.deinit();
        try std.testing.expect(pix.width > 0 and pix.height > 0);

        // Verify high-zoom tiled rendering allocates only a 512x512 tile at 1200% scale
        // and actually rasterizes non-white content (FreeText at x=72..280, y=100..130 -> 864..3360, 1200..1560)
        const tile = doc.renderPageTile(doc.root_ctx, 0, 12.0, 0, false, 1024, 1024, 512, 512).?;
        defer tile.deinit();
        try std.testing.expectEqual(@as(i32, 512), tile.width);
        try std.testing.expectEqual(@as(i32, 512), tile.height);
        var non_white_pixels: usize = 0;
        var idx: usize = 0;
        while (idx + 3 < tile.len) : (idx += 4) {
            if (tile.samples[idx] < 250 or tile.samples[idx + 1] < 250 or tile.samples[idx + 2] < 250) {
                non_white_pixels += 1;
            }
        }
        try std.testing.expect(non_white_pixels > 100);

        // Save to destination PDF
        try doc.save(dst_path, false, &err_buf);
    }

    // Reopen saved PDF and verify persistence
    {
        const reloaded = try Document.open(alloc, io, dst_path, null, &err_buf);
        defer reloaded.deinit();

        const annots = try reloaded.listPageAnnots(alloc, 0);
        defer freePageAnnots(alloc, annots);
        try std.testing.expectEqual(@as(usize, 2), annots.len);

        var found_ft = false;
        var found_ink = false;
        for (annots) |a| {
            if (a.annot_type == .free_text) {
                found_ft = true;
                try std.testing.expect(a.contents != null);
                try std.testing.expectEqualStrings("Updated Text", a.contents.?);
            } else if (a.annot_type == .ink) {
                found_ink = true;
                // Ink vertices moved from x=100..180 by +20 -> 120..200, plus MuPDF's ~8pt stroke margin
                try std.testing.expect(a.x0 >= 110.0 and a.x1 >= 200.0);
            }
        }
        try std.testing.expect(found_ft);
        try std.testing.expect(found_ink);
    }
}
