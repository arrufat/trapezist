const std = @import("std");
const Allocator = std.mem.Allocator;

/// Standard CSS reference DPI divided by PDF point DPI (96 / 72).
pub const PT_TO_CSS_PX: f64 = 96.0 / 72.0;

pub const MIN_ZOOM: f64 = 0.10;
pub const MAX_ZOOM: f64 = 16.00;
pub const PAGE_GAP: f64 = 12.0;
pub const OUTER_PADDING: f64 = 20.0;

pub const ZoomMode = enum {
    /// Fit the width, but fit the whole page when the pages are landscape, so a slide never
    /// runs off the bottom of the window
    fit_width,
    fit_page,
    manual,
};

pub const PageSizePt = struct {
    width: f32,
    height: f32,
};

pub const PageRect = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
};

pub const PageRange = struct {
    start: usize, // inclusive
    end: usize, // exclusive
};

/// A vertical span of the document, in CSS px
pub const Band = struct {
    top: f64,
    bottom: f64,
};

pub const ScrollPos = struct {
    x: f64,
    y: f64,
};

pub const PointPt = extern struct {
    x: f32,
    y: f32,
};

/// Rectangle in unrotated PDF page points (two opposite corners).
pub const RectPt = extern struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,

    pub fn contains(self: RectPt, x_pt: f32, y_pt: f32, pad: f32) bool {
        return x_pt >= self.x0 - pad and x_pt <= self.x1 + pad and y_pt >= self.y0 - pad and y_pt <= self.y1 + pad;
    }

    /// The rectangle with corners `a` and `b`
    pub fn spanning(a: PointPt, b: PointPt) RectPt {
        return .{ .x0 = @min(a.x, b.x), .y0 = @min(a.y, b.y), .x1 = @max(a.x, b.x), .y1 = @max(a.y, b.y) };
    }

    pub fn offset(self: RectPt, dx: f32, dy: f32) RectPt {
        return .{ .x0 = self.x0 + dx, .y0 = self.y0 + dy, .x1 = self.x1 + dx, .y1 = self.y1 + dy };
    }

    /// Moved left or up as far as it takes to end inside a page of `size`, but not past its
    /// left or top edge: what is wider or taller than the page still overflows on the right
    /// or bottom.
    pub fn shiftedOnto(self: RectPt, size: PageSizePt) RectPt {
        const dx = @max(@min(0.0, size.width - self.x1), @min(0.0, -self.x0));
        const dy = @max(@min(0.0, size.height - self.y1), @min(0.0, -self.y0));
        return self.offset(dx, dy);
    }
};

test "RectPt.shiftedOnto moves a rectangle back onto the page" {
    const page: PageSizePt = .{ .width = 100.0, .height = 200.0 };
    // Already inside: unchanged
    const inside: RectPt = .{ .x0 = 10.0, .y0 = 10.0, .x1 = 50.0, .y1 = 50.0 };
    try std.testing.expectEqual(inside, inside.shiftedOnto(page));
    // Past the right and bottom edges: moved back in
    const out = (RectPt{ .x0 = 80.0, .y0 = 190.0, .x1 = 120.0, .y1 = 230.0 }).shiftedOnto(page);
    try std.testing.expectEqual(RectPt{ .x0 = 60.0, .y0 = 160.0, .x1 = 100.0, .y1 = 200.0 }, out);
    // Wider than the page: stops at the left edge and overflows on the right
    const wide = (RectPt{ .x0 = 30.0, .y0 = 0.0, .x1 = 180.0, .y1 = 10.0 }).shiftedOnto(page);
    try std.testing.expectEqual(RectPt{ .x0 = 0.0, .y0 = 0.0, .x1 = 150.0, .y1 = 10.0 }, wide);
}

/// Axis-aligned rectangle in view space: rotated page points relative to the page's top-left.
pub const ViewRect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

pub const HitResult = struct {
    page_index: usize,
    x_pt: f32,
    y_pt: f32,
};

/// Pages rendered larger than this (physical px) on either axis are drawn as tiles.
pub const TILE_THRESHOLD_PX: i32 = 2048;
pub const TILE_SIZE_PX: i32 = 512;

/// Size of a page rendering in physical device pixels.
pub const PixelSize = struct {
    w: i32,
    h: i32,

    pub fn needsTiles(self: PixelSize) bool {
        return self.w > TILE_THRESHOLD_PX or self.h > TILE_THRESHOLD_PX;
    }
};

/// One TILE_SIZE_PX square (clipped at the page edge) of a tiled page rendering.
pub const Tile = struct {
    x: u16,
    y: u16,
    /// Physical-pixel rectangle of this tile within the page rendering
    clip_x: i32,
    clip_y: i32,
    clip_w: i32,
    clip_h: i32,
    /// Destination edges relative to the page's top-left corner, in CSS px
    dest_x0: f64,
    dest_y0: f64,
    dest_x1: f64,
    dest_y1: f64,
};

/// Iterates the tiles of one page that intersect the viewport, row by row.
pub const TileIterator = struct {
    page_w: f64,
    page_h: f64,
    size: PixelSize,
    tx0: i32 = 0,
    tx1: i32 = 0,
    ty1: i32 = 0,
    tx: i32 = 0,
    ty: i32 = 0,

    pub fn next(it: *TileIterator) ?Tile {
        while (it.ty < it.ty1) {
            if (it.tx >= it.tx1) {
                it.tx = it.tx0;
                it.ty += 1;
                continue;
            }
            const tx = it.tx;
            it.tx += 1;

            const cx = tx * TILE_SIZE_PX;
            const cy = it.ty * TILE_SIZE_PX;
            const cw = @min(TILE_SIZE_PX, it.size.w - cx);
            const ch = @min(TILE_SIZE_PX, it.size.h - cy);
            if (cw <= 0 or ch <= 0) continue;

            const fw: f64 = @floatFromInt(it.size.w);
            const fh: f64 = @floatFromInt(it.size.h);
            return .{
                .x = @intCast(tx),
                .y = @intCast(it.ty),
                .clip_x = cx,
                .clip_y = cy,
                .clip_w = cw,
                .clip_h = ch,
                .dest_x0 = it.page_w * (@as(f64, @floatFromInt(cx)) / fw),
                .dest_y0 = it.page_h * (@as(f64, @floatFromInt(cy)) / fh),
                .dest_x1 = it.page_w * (@as(f64, @floatFromInt(cx + cw)) / fw),
                .dest_y1 = it.page_h * (@as(f64, @floatFromInt(cy + ch)) / fh),
            };
        }
        return null;
    }
};

/// Pure-Zig continuous vertical document layout calculator.
/// All coordinates are in logical GTK CSS pixels.
pub const DocumentLayout = struct {
    allocator: Allocator,
    page_sizes_pt: []PageSizePt = &.{},
    page_rects: []PageRect = &.{},
    /// The span each page's row owns: when not continuous, a row's slot is at least a
    /// viewport tall, so scrolling within it shows no other row
    page_slots: []Band = &.{},

    zoom_mode: ZoomMode = .fit_width,
    /// Two pages side by side
    dual: bool = false,
    /// Current logical zoom factor (1.0 == 100% at 96 DPI).
    zoom: f64 = 1.0,
    /// Page rotation in degrees (0, 90, 180, 270).
    rotation_deg: i32 = 0,
    viewport_width: f64 = 800.0,
    viewport_height: f64 = 600.0,
    /// Space left and right of the pages at Fit Width; 0 puts them edge to edge
    fit_width_padding: f64 = OUTER_PADDING,
    /// Space between pages, and below the last one when wider than the padding
    page_gap: f64 = PAGE_GAP,
    /// Pages follow each other; otherwise a row of pages is shown at a time
    continuous: bool = true,
    /// In dual mode, pair pages 1|2, 3|4…; otherwise page 1 is alone, like a cover
    odd_left: bool = false,
    /// Space between the two pages of a dual row; unset, the page gap
    pair_gap: ?f64 = null,
    /// Right to left: dual rows run from the right
    rtl: bool = false,

    total_width: f64 = 0.0,
    total_height: f64 = 0.0,

    pub fn init(allocator: Allocator) DocumentLayout {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DocumentLayout) void {
        if (self.page_sizes_pt.len > 0) self.allocator.free(self.page_sizes_pt);
        if (self.page_rects.len > 0) self.allocator.free(self.page_rects);
        if (self.page_slots.len > 0) self.allocator.free(self.page_slots);
        self.page_sizes_pt = &.{};
        self.page_rects = &.{};
        self.page_slots = &.{};
    }

    pub fn setPages(self: *DocumentLayout, sizes: []const PageSizePt) !void {
        self.deinit();
        errdefer self.deinit();

        self.page_sizes_pt = try self.allocator.dupe(PageSizePt, sizes);
        self.page_rects = try self.allocator.alloc(PageRect, sizes.len);
        self.page_slots = try self.allocator.alloc(Band, sizes.len);
        self.recompute();
    }

    pub fn clear(self: *DocumentLayout) void {
        self.deinit();
        self.total_width = 0.0;
        self.total_height = 0.0;
    }

    pub fn pageCount(self: *const DocumentLayout) usize {
        return self.page_rects.len;
    }

    pub fn setViewport(self: *DocumentLayout, width: f64, height: f64) void {
        self.viewport_width = @max(1.0, width);
        self.viewport_height = @max(1.0, height);
        self.recompute();
    }

    pub fn setZoomMode(self: *DocumentLayout, mode: ZoomMode) void {
        self.zoom_mode = mode;
        self.recompute();
    }

    fn pairGap(self: *const DocumentLayout) f64 {
        return self.pair_gap orelse self.page_gap;
    }

    fn isDual(self: *const DocumentLayout) bool {
        return self.dual and self.page_sizes_pt.len >= 2;
    }

    /// First page of the row holding `page_index`
    pub fn rowStart(self: *const DocumentLayout, page_index: usize) usize {
        if (!self.isDual()) return page_index;
        if (self.odd_left) return page_index & ~@as(usize, 1);
        // Page 1 alone, then 2|3, 4|5…
        return if (page_index == 0) 0 else page_index - ((page_index - 1) & 1);
    }

    /// One past the last page of the row starting at `row_start`
    pub fn rowEnd(self: *const DocumentLayout, row_start: usize) usize {
        const n = self.page_sizes_pt.len;
        if (!self.isDual()) return @min(n, row_start + 1);
        if (!self.odd_left and row_start == 0) return @min(n, 1);
        return @min(n, row_start + 2);
    }

    /// The span the row of `page_index` owns (see `page_slots`)
    pub fn rowBand(self: *const DocumentLayout, page_index: usize) Band {
        if (self.page_slots.len == 0) return .{ .top = 0, .bottom = self.total_height };
        return self.page_slots[@min(page_index, self.page_slots.len - 1)];
    }

    /// First page of the row whose slot holds `y`
    pub fn pageAtY(self: *const DocumentLayout, y: f64) usize {
        const n = self.page_slots.len;
        if (n == 0) return 0;
        const i = std.sort.partitionPoint(Band, self.page_slots[0 .. n - 1], y, struct {
            fn endsAtOrAbove(target_y: f64, b: Band) bool {
                return b.bottom <= target_y;
            }
        }.endsAtOrAbove);
        return self.rowStart(i);
    }

    pub fn setManualZoom(self: *DocumentLayout, new_zoom: f64) void {
        self.zoom_mode = .manual;
        self.zoom = std.math.clamp(new_zoom, MIN_ZOOM, MAX_ZOOM);
        self.recompute();
    }

    pub fn rotateBy(self: *DocumentLayout, delta_deg: i32) void {
        self.rotation_deg = @mod(self.rotation_deg + delta_deg, 360);
        self.recompute();
    }

    pub fn rotatedSizePt(self: *const DocumentLayout, sz: PageSizePt) PageSizePt {
        if (self.rotation_deg == 90 or self.rotation_deg == 270) {
            return .{ .width = sz.height, .height = sz.width };
        }
        return sz;
    }

    /// Size of `page_index` rendered at the current zoom and rotation, in physical pixels.
    pub fn pagePixelSize(self: *const DocumentLayout, page_index: usize, surface_scale: f64) PixelSize {
        const eff_scale: f64 = @floatCast(self.effectiveRenderScale(surface_scale));
        const sz = self.rotatedSizePt(self.page_sizes_pt[page_index]);
        return .{
            .w = @max(1, @as(i32, @intFromFloat(@round(@as(f64, sz.width) * eff_scale)))),
            .h = @max(1, @as(i32, @intFromFloat(@round(@as(f64, sz.height) * eff_scale)))),
        };
    }

    /// Tiles of `page_index` (rendered at `size`) that intersect the viewport when
    /// scrolled to `(scroll_x, scroll_y)`.
    pub fn visibleTiles(self: *const DocumentLayout, page_index: usize, size: PixelSize, scroll_x: f64, scroll_y: f64) TileIterator {
        const rect = self.page_rects[page_index];
        var it: TileIterator = .{ .page_w = rect.width, .page_h = rect.height, .size = size };

        const vis_x0 = @max(0.0, scroll_x - rect.x);
        const vis_y0 = @max(0.0, scroll_y - rect.y);
        const vis_x1 = @min(rect.width, scroll_x + self.viewport_width - rect.x);
        const vis_y1 = @min(rect.height, scroll_y + self.viewport_height - rect.y);
        if (vis_x1 <= vis_x0 or vis_y1 <= vis_y0) return it;

        const px_per_css_x = @as(f64, @floatFromInt(size.w)) / @max(1.0, rect.width);
        const px_per_css_y = @as(f64, @floatFromInt(size.h)) / @max(1.0, rect.height);
        const tiles_x = @divCeil(size.w, TILE_SIZE_PX);
        const tiles_y = @divCeil(size.h, TILE_SIZE_PX);

        it.tx0 = std.math.clamp(@divFloor(@as(i32, @intFromFloat(vis_x0 * px_per_css_x)), TILE_SIZE_PX), 0, tiles_x);
        it.ty = std.math.clamp(@divFloor(@as(i32, @intFromFloat(vis_y0 * px_per_css_y)), TILE_SIZE_PX), 0, tiles_y);
        it.tx1 = std.math.clamp(@divCeil(@as(i32, @intFromFloat(@ceil(vis_x1 * px_per_css_x))), TILE_SIZE_PX), 0, tiles_x);
        it.ty1 = std.math.clamp(@divCeil(@as(i32, @intFromFloat(@ceil(vis_y1 * px_per_css_y))), TILE_SIZE_PX), 0, tiles_y);
        it.tx = it.tx0;
        return it;
    }

    /// Physical MuPDF render scale factor (PDF points -> physical device pixels).
    pub fn effectiveRenderScale(self: *const DocumentLayout, surface_scale: f64) f32 {
        const s = @max(0.5, surface_scale);
        return @floatCast(self.zoom * PT_TO_CSS_PX * s);
    }

    /// Quantized integer key for cache lookups at the given surface scale.
    pub fn scaleKey(self: *const DocumentLayout, surface_scale: f64) u32 {
        const eff = self.effectiveRenderScale(surface_scale);
        const scaled = @round(@as(f64, eff) * 1000.0);
        return @intFromFloat(std.math.clamp(scaled, 1.0, @as(f64, std.math.maxInt(u32))));
    }

    pub fn recompute(self: *DocumentLayout) void {
        if (self.page_sizes_pt.len == 0) {
            self.total_width = self.viewport_width;
            self.total_height = self.viewport_height;
            return;
        }

        // Compute max page dimensions (in CSS px at 100% zoom) for fit modes.
        var max_w_css: f64 = 1.0;
        var max_h_css: f64 = 1.0;
        for (self.page_sizes_pt) |raw_sz| {
            const sz = self.rotatedSizePt(raw_sz);
            const w = @as(f64, sz.width) * PT_TO_CSS_PX;
            const h = @as(f64, sz.height) * PT_TO_CSS_PX;
            if (w > max_w_css) max_w_css = w;
            if (h > max_h_css) max_h_css = h;
        }

        const side_pad = if (self.zoom_mode == .fit_width) self.fit_width_padding else OUTER_PADDING;
        const avail_w = @max(64.0, self.viewport_width - 2.0 * side_pad);
        const avail_h = @max(64.0, self.viewport_height - 2.0 * OUTER_PADDING);
        const is_dual = self.isDual();
        const fit_row_w_css = if (is_dual) max_w_css * 2.0 + self.pairGap() else max_w_css;

        const zw = avail_w / fit_row_w_css;
        const zh = avail_h / max_h_css;
        switch (self.zoom_mode) {
            .fit_width => {
                // Landscape by the largest page, like Papers' automatic zoom
                const landscape = max_h_css < max_w_css;
                self.zoom = std.math.clamp(if (landscape) @min(zw, zh) else zw, MIN_ZOOM, MAX_ZOOM);
            },
            .fit_page => {
                self.zoom = std.math.clamp(@min(zw, zh), MIN_ZOOM, MAX_ZOOM);
            },
            .manual => {
                self.zoom = std.math.clamp(self.zoom, MIN_ZOOM, MAX_ZOOM);
            },
        }

        const px_per_pt = self.zoom * PT_TO_CSS_PX;
        const max_row_w = if (is_dual) (max_w_css * self.zoom * 2.0 + self.pairGap()) else (max_w_css * self.zoom);
        // Rounded, so a row that fits exactly doesn't scroll sideways by a rounding error
        const canvas_w = @max(self.viewport_width, @round(max_row_w + 2.0 * side_pad));

        // Continuous rows follow each other; otherwise each row gets a slot at least a
        // viewport tall, centered in it
        var y: f64 = if (self.continuous) OUTER_PADDING else 0.0;
        var i: usize = 0;
        while (i < self.page_sizes_pt.len) {
            const end = self.rowEnd(i);
            var row_h: f64 = 0.0;
            for (i..end) |p| {
                const sz = self.rotatedSizePt(self.page_sizes_pt[p]);
                row_h = @max(row_h, @ceil(@as(f64, sz.height) * px_per_pt));
            }
            const slot_top = y;
            const slot_h = @max(self.viewport_height, row_h + 2.0 * OUTER_PADDING);
            const row_y = if (self.continuous) y else y + @max(OUTER_PADDING, @floor((slot_h - row_h) * 0.5));
            self.layoutRow(i, end, @floor(row_y), canvas_w, px_per_pt, is_dual);
            if (self.continuous) {
                for (i..end) |p| self.page_slots[p] = .{ .top = slot_top, .bottom = slot_top + row_h };
                y += row_h + self.page_gap;
            } else {
                for (i..end) |p| self.page_slots[p] = .{ .top = slot_top, .bottom = slot_top + slot_h };
                y += slot_h;
            }
            i = end;
        }

        // The last page keeps a wide gap (room for thumbnail labels), else the padding
        const total_h = if (self.continuous) (y - self.page_gap) + @max(OUTER_PADDING, self.page_gap) else y;
        self.total_width = canvas_w;
        self.total_height = @max(self.viewport_height, total_h);
    }

    /// Place pages [start, end), one row, at `y`
    fn layoutRow(self: *DocumentLayout, start: usize, end: usize, y: f64, canvas_w: f64, px_per_pt: f64, is_dual: bool) void {
        var w: [2]f64 = undefined;
        var h: [2]f64 = undefined;
        for (start..end, 0..) |p, k| {
            const sz = self.rotatedSizePt(self.page_sizes_pt[p]);
            w[k] = @ceil(@as(f64, sz.width) * px_per_pt);
            h[k] = @ceil(@as(f64, sz.height) * px_per_pt);
        }
        if (end - start == 2) {
            // Rounded-up widths can overshoot an edge-to-edge row by under a pixel
            const start_x = @max(0.0, @floor((canvas_w - (w[0] + self.pairGap() + w[1])) * 0.5));
            const first = if (self.rtl) start + 1 else start;
            const second = if (self.rtl) start else start + 1;
            const wf = if (self.rtl) w[1] else w[0];
            self.page_rects[first] = .{ .x = start_x, .y = y, .width = wf, .height = h[first - start] };
            self.page_rects[second] = .{ .x = start_x + wf + self.pairGap(), .y = y, .width = w[second - start], .height = h[second - start] };
            return;
        }
        const center = canvas_w * 0.5;
        const x = if (!is_dual)
            @floor((canvas_w - w[0]) * 0.5)
        else blk: {
            // A page alone in a dual row keeps its column: the cover on the second
            // side, a last page on the first
            const cover = start == 0 and !self.odd_left;
            const right_column = cover != self.rtl;
            break :blk if (right_column) @floor(center + self.pairGap() * 0.5) else @floor(center - self.pairGap() * 0.5 - w[0]);
        };
        self.page_rects[start] = .{ .x = @max(0.0, x), .y = y, .width = w[0], .height = h[0] };
    }

    fn firstPageEndingAtOrAfter(self: *const DocumentLayout, y: f64) usize {
        return std.sort.partitionPoint(PageRect, self.page_rects, y, struct {
            fn endsBefore(target_y: f64, r: PageRect) bool {
                return r.y + r.height < target_y;
            }
        }.endsBefore);
    }

    /// O(log N) binary search returning visible page range [start, end),
    /// optionally expanded by `prefetch` pages above and below.
    pub fn visibleRange(self: *const DocumentLayout, scroll_y: f64, viewport_h: f64, prefetch: usize) PageRange {
        const n = self.page_rects.len;
        if (n == 0) return .{ .start = 0, .end = 0 };

        const view_bottom = scroll_y + @max(1.0, viewport_h);
        var vis_start = self.firstPageEndingAtOrAfter(scroll_y);
        if (vis_start < n) vis_start = self.rowStart(vis_start);

        // First page whose top > view_bottom
        const vis_end = vis_start + std.sort.partitionPoint(PageRect, self.page_rects[vis_start..], view_bottom, struct {
            fn startsAtOrAbove(bottom: f64, r: PageRect) bool {
                return r.y <= bottom;
            }
        }.startsAtOrAbove);

        const start = if (vis_start > prefetch) vis_start - prefetch else 0;
        const end = @min(n, vis_end + prefetch);
        return .{ .start = start, .end = end };
    }

    /// 0-based page index closest to the vertical center of the viewport.
    pub fn currentPage(self: *const DocumentLayout, scroll_y: f64, viewport_h: f64) usize {
        const n = self.page_rects.len;
        if (n == 0) return 0;

        // The last page is the fallback when the center lies below every page
        // A page counts until halfway through the gap below it
        const mid_y = scroll_y + viewport_h * 0.5 - self.page_gap * 0.5;
        return std.sort.partitionPoint(PageRect, self.page_rects[0 .. n - 1], mid_y, struct {
            fn endsAbove(center_y: f64, r: PageRect) bool {
                return r.y + r.height < center_y;
            }
        }.endsAbove);
    }

    /// Scroll position to bring the top of `page_index` into view.
    pub fn pageTopScrollY(self: *const DocumentLayout, page_index: usize) f64 {
        return self.viewYScrollY(page_index, 0.0);
    }

    /// Scroll position to bring an unrotated y-only destination `y_pt` (link target,
    /// outline entry) near the top of the viewport. On 90°/270° rotations that line
    /// runs vertically on screen, so the page top is used.
    pub fn pagePointScrollY(self: *const DocumentLayout, page_index: usize, y_pt: f32) f64 {
        const view_y: f32 = switch (self.rotation_deg) {
            90, 270 => 0.0,
            180 => if (page_index < self.page_sizes_pt.len) self.page_sizes_pt[page_index].height - y_pt else y_pt,
            else => y_pt,
        };
        return self.viewYScrollY(page_index, view_y);
    }

    /// Scroll position to bring view-space offset `view_y_pt` (rotated page points
    /// from the page top) near the top of the viewport.
    pub fn viewYScrollY(self: *const DocumentLayout, page_index: usize, view_y_pt: f32) f64 {
        if (self.page_rects.len == 0) return 0.0;
        const idx = @min(page_index, self.page_rects.len - 1);
        const offset_css = @as(f64, @max(0.0, view_y_pt)) * self.zoom * PT_TO_CSS_PX;
        return @max(0.0, self.page_rects[idx].y + offset_css - OUTER_PADDING * 0.5);
    }

    /// Axis-aligned view-space rectangle covering an unrotated page-space rectangle.
    pub fn pageRectToView(self: *const DocumentLayout, page_index: usize, r: RectPt) ViewRect {
        const p0 = self.pagePtToViewPt(page_index, r.x0, r.y0);
        const p1 = self.pagePtToViewPt(page_index, r.x1, r.y1);
        return .{
            .x = @min(p0.x, p1.x),
            .y = @min(p0.y, p1.y),
            .w = @abs(p1.x - p0.x),
            .h = @abs(p1.y - p0.y),
        };
    }

    /// Convert a view-space point (relative to top-left of the rendered/rotated page, in points)
    /// into unrotated MuPDF doc-space page points.
    pub fn viewPtToPagePt(self: *const DocumentLayout, page_index: usize, vx: f32, vy: f32) PointPt {
        if (page_index >= self.page_sizes_pt.len) return .{ .x = vx, .y = vy };
        const sz = self.page_sizes_pt[page_index];
        return switch (self.rotation_deg) {
            90 => .{ .x = vy, .y = sz.height - vx },
            180 => .{ .x = sz.width - vx, .y = sz.height - vy },
            270 => .{ .x = sz.width - vy, .y = vx },
            else => .{ .x = vx, .y = vy },
        };
    }

    /// Convert an unrotated MuPDF doc-space page point into view-space points
    /// (relative to top-left of the rendered/rotated page).
    pub fn pagePtToViewPt(self: *const DocumentLayout, page_index: usize, px: f32, py: f32) PointPt {
        if (page_index >= self.page_sizes_pt.len) return .{ .x = px, .y = py };
        const sz = self.page_sizes_pt[page_index];
        return switch (self.rotation_deg) {
            90 => .{ .x = sz.height - py, .y = px },
            180 => .{ .x = sz.width - px, .y = sz.height - py },
            270 => .{ .x = py, .y = sz.width - px },
            else => .{ .x = px, .y = py },
        };
    }

    /// Hit-test a document-space CSS pixel coordinate `(doc_x, doc_y)` against page rects,
    /// returning the page index and unrotated PDF-point coordinates `(x_pt, y_pt)` if inside a page.
    pub fn hitTest(self: *const DocumentLayout, doc_x: f64, doc_y: f64) ?HitResult {
        const n = self.page_rects.len;
        if (n == 0 or self.zoom <= 0.0) return null;

        const lo = self.firstPageEndingAtOrAfter(doc_y);
        if (lo >= n) return null;
        const inv_scale = 1.0 / (self.zoom * PT_TO_CSS_PX);

        // Check candidate page and its dual-page sibling(s) sharing the same row
        const check_start = if (lo > 0) lo - 1 else 0;
        const check_end = @min(n, lo + 2);
        for (check_start..check_end) |idx| {
            const r = self.page_rects[idx];
            if (doc_y >= r.y and doc_y <= r.y + r.height and doc_x >= r.x and doc_x <= r.x + r.width) {
                const vx: f32 = @floatCast((doc_x - r.x) * inv_scale);
                const vy: f32 = @floatCast((doc_y - r.y) * inv_scale);
                const pt = self.viewPtToPagePt(idx, vx, vy);
                return .{
                    .page_index = idx,
                    .x_pt = pt.x,
                    .y_pt = pt.y,
                };
            }
        }
        return null;
    }

    /// Compute the new scroll position after a zoom change so the document point
    /// under `(anchor_x, anchor_y)` in viewport coordinates remains stationary.
    pub fn zoomAnchorScroll(
        old_scroll_x: f64,
        old_scroll_y: f64,
        old_zoom: f64,
        new_zoom: f64,
        anchor_x: f64,
        anchor_y: f64,
        old_total_w: f64,
        new_total_w: f64,
    ) ScrollPos {
        if (old_zoom <= 0.0 or new_zoom <= 0.0) {
            return .{ .x = old_scroll_x, .y = old_scroll_y };
        }
        const ratio = new_zoom / old_zoom;

        // Vertical scales proportionally around anchor_y
        const doc_y = old_scroll_y + anchor_y;
        const new_y = @max(0.0, doc_y * ratio - anchor_y);

        // Horizontal accounts for horizontal centering offset when total width changes
        const old_center_x = old_total_w * 0.5;
        const new_center_x = new_total_w * 0.5;
        const rel_x = (old_scroll_x + anchor_x) - old_center_x;
        const new_x = @max(0.0, new_center_x + rel_x * ratio - anchor_x);

        return .{ .x = new_x, .y = new_y };
    }
};

// ---------------- Unit Tests ----------------

test "fit_width and manual zoom layout" {
    var layout = DocumentLayout.init(std.testing.allocator);
    defer layout.deinit();

    const pages = [_]PageSizePt{
        .{ .width = 612, .height = 792 }, // US Letter
        .{ .width = 612, .height = 792 },
        .{ .width = 612, .height = 792 },
    };
    layout.setViewport(1000, 800);
    try layout.setPages(&pages);

    // At fit_width, avail_w = 1000 - 40 = 960; page_w_css = 612 * (96/72) = 816
    try std.testing.expectApproxEqAbs(@as(f64, 960.0 / 816.0), layout.zoom, 1e-6);
    try std.testing.expectEqual(@as(usize, 3), layout.pageCount());
    try std.testing.expect(layout.page_rects[1].y > layout.page_rects[0].y + layout.page_rects[0].height);

    // Switch to manual 100%
    layout.setManualZoom(1.0);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), layout.zoom, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 816.0), layout.page_rects[0].width, 1.0);
    try std.testing.expectApproxEqAbs(@as(f64, 1056.0), layout.page_rects[0].height, 1.0);
}

test "fit_width fits the whole page when pages are landscape" {
    var layout = DocumentLayout.init(std.testing.allocator);
    defer layout.deinit();

    // 16:9 slides, 960x540 css px at 100%, in a tall window
    const pages = [_]PageSizePt{ .{ .width = 720, .height = 405 }, .{ .width = 720, .height = 405 } };
    layout.setViewport(1000, 500);
    try layout.setPages(&pages);

    // Width would allow (1000 - 40) / 960 = 1.0, but height allows only (500 - 40) / 540
    try std.testing.expectApproxEqAbs(@as(f64, 460.0 / 540.0), layout.zoom, 1e-6);

    // Turned to portrait, the same pages fit the width again: (1000 - 40) / 540
    layout.rotateBy(90);
    try std.testing.expectApproxEqAbs(@as(f64, 960.0 / 540.0), layout.zoom, 1e-6);
}

test "fit_width without padding puts pages edge to edge" {
    var layout = DocumentLayout.init(std.testing.allocator);
    defer layout.deinit();
    layout.fit_width_padding = 0;

    const pages = [_]PageSizePt{ .{ .width = 612, .height = 792 }, .{ .width = 612, .height = 792 } };
    layout.setViewport(1000, 800);
    try layout.setPages(&pages);

    try std.testing.expectApproxEqAbs(@as(f64, 1000.0 / 816.0), layout.zoom, 1e-6);
    try std.testing.expectEqual(@as(f64, 0.0), layout.page_rects[0].x);
    try std.testing.expectApproxEqAbs(@as(f64, 1000.0), layout.page_rects[0].width, 1.0);
    try std.testing.expectEqual(@as(f64, 1000.0), layout.total_width);

    // Other zooms keep their padding
    layout.setManualZoom(0.5);
    try std.testing.expect(layout.page_rects[0].x >= OUTER_PADDING);
}

test "visibleRange binary search and prefetch" {
    var layout = DocumentLayout.init(std.testing.allocator);
    defer layout.deinit();

    var pages: [100]PageSizePt = undefined;
    for (&pages) |*p| p.* = .{ .width = 600, .height = 750 }; // 800x1000 css px at 100%
    layout.setViewport(1000, 900);
    layout.setManualZoom(1.0);
    try layout.setPages(&pages);

    // Top of document
    const r0 = layout.visibleRange(0, 900, 0);
    try std.testing.expectEqual(@as(usize, 0), r0.start);
    try std.testing.expectEqual(@as(usize, 1), r0.end);

    // With prefetch = 2
    const r0p = layout.visibleRange(0, 900, 2);
    try std.testing.expectEqual(@as(usize, 0), r0p.start);
    try std.testing.expectEqual(@as(usize, 3), r0p.end);

    // Mid-document around page 50
    const y50 = layout.page_rects[50].y;
    const r50 = layout.visibleRange(y50, 900, 2);
    try std.testing.expectEqual(@as(usize, 48), r50.start);
    try std.testing.expect(r50.end >= 53);
    try std.testing.expectEqual(@as(usize, 50), layout.currentPage(y50, 900));
}

test "zoomAnchorScroll preserves focal point" {
    const pos = DocumentLayout.zoomAnchorScroll(
        0.0,
        1000.0,
        1.0,
        2.0,
        500.0,
        400.0,
        1000.0,
        2000.0,
    );
    // old doc_y = 1400 -> scaled = 2800 -> new_y = 2800 - 400 = 2400
    try std.testing.expectApproxEqAbs(@as(f64, 2400.0), pos.y, 1e-6);
    // old rel_x = 0 -> new_center = 1000 -> new_x = 1000 - 500 = 500
    try std.testing.expectApproxEqAbs(@as(f64, 500.0), pos.x, 1e-6);
}

test "rotateBy swaps width and height at 90 and 270 degrees" {
    var layout = DocumentLayout.init(std.testing.allocator);
    defer layout.deinit();

    const pages = [_]PageSizePt{.{ .width = 600, .height = 900 }};
    layout.setViewport(1000, 1000);
    layout.setManualZoom(1.0);
    try layout.setPages(&pages);

    const orig_w = layout.page_rects[0].width;
    const orig_h = layout.page_rects[0].height;
    layout.rotateBy(90);
    try std.testing.expectEqual(@as(i32, 90), layout.rotation_deg);
    try std.testing.expectApproxEqAbs(orig_h, layout.page_rects[0].width, 1e-6);
    try std.testing.expectApproxEqAbs(orig_w, layout.page_rects[0].height, 1e-6);

    layout.rotateBy(-90);
    try std.testing.expectEqual(@as(i32, 0), layout.rotation_deg);
    try std.testing.expectApproxEqAbs(orig_w, layout.page_rects[0].width, 1e-6);
}

test "dual page layout pairs pages side by side and hitTests both" {
    var layout = DocumentLayout.init(std.testing.allocator);
    defer layout.deinit();

    const pages = [_]PageSizePt{
        .{ .width = 600, .height = 800 },
        .{ .width = 600, .height = 800 },
        .{ .width = 600, .height = 800 },
    };
    layout.setViewport(1600, 1000);
    layout.setManualZoom(0.5);
    layout.dual = true;
    layout.odd_left = true;
    try layout.setPages(&pages);

    // Pages 0 and 1 share row y, with page 1 to the right of page 0
    try std.testing.expectApproxEqAbs(layout.page_rects[0].y, layout.page_rects[1].y, 1e-6);
    try std.testing.expect(layout.page_rects[1].x > layout.page_rects[0].x + layout.page_rects[0].width);
    // Page 2 is on the next row
    try std.testing.expect(layout.page_rects[2].y > layout.page_rects[0].y + layout.page_rects[0].height);

    // hitTest hits both page 0 and page 1 accurately
    const h0 = layout.hitTest(layout.page_rects[0].x + 10, layout.page_rects[0].y + 10).?;
    try std.testing.expectEqual(@as(usize, 0), h0.page_index);
    const h1 = layout.hitTest(layout.page_rects[1].x + 10, layout.page_rects[1].y + 10).?;
    try std.testing.expectEqual(@as(usize, 1), h1.page_index);
}

test "pageRectToView and pagePointScrollY follow rotation" {
    var layout = DocumentLayout.init(std.testing.allocator);
    defer layout.deinit();

    const pages = [_]PageSizePt{.{ .width = 600, .height = 800 }};
    try layout.setPages(&pages);
    layout.setViewport(1000, 1000);
    const r = RectPt{ .x0 = 100, .y0 = 50, .x1 = 200, .y1 = 70 };

    layout.rotateBy(0);
    var v = layout.pageRectToView(0, r);
    try std.testing.expectEqual(ViewRect{ .x = 100, .y = 50, .w = 100, .h = 20 }, v);

    layout.rotateBy(90);
    v = layout.pageRectToView(0, r);
    try std.testing.expectEqual(ViewRect{ .x = 730, .y = 100, .w = 20, .h = 100 }, v);
    try std.testing.expectEqual(layout.pageTopScrollY(0), layout.pagePointScrollY(0, 50));

    layout.rotateBy(90);
    v = layout.pageRectToView(0, r);
    try std.testing.expectEqual(ViewRect{ .x = 400, .y = 730, .w = 100, .h = 20 }, v);
    try std.testing.expectEqual(layout.viewYScrollY(0, 750), layout.pagePointScrollY(0, 50));
}

test "visibleTiles covers only the on-screen part of a deep-zoomed page" {
    var layout = DocumentLayout.init(std.testing.allocator);
    defer layout.deinit();

    const pages = [_]PageSizePt{.{ .width = 600, .height = 800 }};
    try layout.setPages(&pages);
    layout.setViewport(800, 600);
    layout.setManualZoom(4.0);

    const size = layout.pagePixelSize(0, 1.0);
    try std.testing.expect(size.needsTiles());

    // Scrolled to the page's top-left corner: only the tiles under the 800x600 viewport
    const rect = layout.page_rects[0];
    var it = layout.visibleTiles(0, size, rect.x, rect.y);
    var n: usize = 0;
    var max_x: f64 = 0;
    var max_y: f64 = 0;
    while (it.next()) |t| : (n += 1) {
        try std.testing.expect(t.clip_w > 0 and t.clip_w <= TILE_SIZE_PX);
        try std.testing.expect(t.dest_x0 < 800 and t.dest_y0 < 600);
        max_x = @max(max_x, t.dest_x1);
        max_y = @max(max_y, t.dest_y1);
    }
    // At surface scale 1 one physical px is one CSS px: ceil(800/512) x ceil(600/512) tiles
    try std.testing.expectEqual(@as(usize, 2 * 2), n);
    try std.testing.expect(max_x >= 800 and max_y >= 600);

    // Scrolled past the page: nothing
    var none = layout.visibleTiles(0, size, rect.x, rect.y + rect.height + 10);
    try std.testing.expectEqual(@as(?Tile, null), none.next());
}

test "viewPtToPagePt and pagePtToViewPt round-trip across all rotations" {
    var layout = DocumentLayout.init(std.testing.allocator);
    defer layout.deinit();

    const pages = [_]PageSizePt{.{ .width = 600, .height = 800 }};
    try layout.setPages(&pages);

    const rotations = [_]i32{ 0, 90, 180, 270 };
    for (rotations) |rot| {
        layout.rotation_deg = rot;
        const orig = PointPt{ .x = 123.5, .y = 456.25 };
        const view = layout.pagePtToViewPt(0, orig.x, orig.y);
        const back = layout.viewPtToPagePt(0, view.x, view.y);
        try std.testing.expectApproxEqAbs(orig.x, back.x, 1e-4);
        try std.testing.expectApproxEqAbs(orig.y, back.y, 1e-4);
    }
}

test "dual rows: a cover page alone, and right to left" {
    var layout = DocumentLayout.init(std.testing.allocator);
    defer layout.deinit();
    const pages: [4]PageSizePt = @splat(.{ .width = 300, .height = 400 });
    layout.setViewport(1000, 800);
    layout.setManualZoom(1.0);
    layout.dual = true;
    layout.odd_left = true;
    try layout.setPages(&pages);

    // Odd pages left: 1|2, 3|4
    try std.testing.expectEqual(@as(usize, 2), layout.rowStart(3));
    try std.testing.expectEqual(layout.page_rects[0].y, layout.page_rects[1].y);
    try std.testing.expect(layout.page_rects[0].x < layout.page_rects[1].x);

    // Cover: 1 alone on the right, then 2|3, then 4 alone on the left
    layout.odd_left = false;
    layout.recompute();
    try std.testing.expectEqual(@as(usize, 0), layout.rowStart(0));
    try std.testing.expectEqual(@as(usize, 1), layout.rowStart(2));
    try std.testing.expectEqual(@as(usize, 3), layout.rowStart(3));
    try std.testing.expectEqual(@as(usize, 1), layout.rowEnd(0));
    try std.testing.expect(layout.page_rects[0].x >= 500);
    try std.testing.expect(layout.page_rects[3].x + layout.page_rects[3].width <= 500);
    try std.testing.expectEqual(layout.page_rects[1].y, layout.page_rects[2].y);
    try std.testing.expect(layout.page_rects[1].y > layout.page_rects[0].y);
    // The cover lines up with the right page of the next row
    try std.testing.expectEqual(layout.page_rects[2].x, layout.page_rects[0].x);

    // Right to left mirrors the rows
    layout.rtl = true;
    layout.recompute();
    try std.testing.expect(layout.page_rects[0].x + layout.page_rects[0].width <= 500);
    try std.testing.expect(layout.page_rects[2].x < layout.page_rects[1].x);
    try std.testing.expect(layout.page_rects[3].x >= 500);
}

test "non-continuous rows each own a slot a viewport tall" {
    var layout = DocumentLayout.init(std.testing.allocator);
    defer layout.deinit();
    const pages: [3]PageSizePt = @splat(.{ .width = 300, .height = 300 });
    layout.setViewport(1000, 800);
    layout.setManualZoom(1.0);
    layout.continuous = false;
    try layout.setPages(&pages);

    for (0..3) |i| {
        const band = layout.rowBand(i);
        const r = layout.page_rects[i];
        try std.testing.expectApproxEqAbs(@as(f64, 800), band.bottom - band.top, 1e-6);
        try std.testing.expectApproxEqAbs(@as(f64, 800) * @as(f64, @floatFromInt(i)), band.top, 1e-6);
        // Centered in its slot
        try std.testing.expectApproxEqAbs(band.top + (800 - r.height) / 2, r.y, 1.0);
        try std.testing.expectEqual(i, layout.pageAtY(band.top + 1));
        try std.testing.expectEqual(i, layout.currentPage(band.top, 800));
    }
    try std.testing.expectApproxEqAbs(@as(f64, 2400), layout.total_height, 1e-6);

    // A page taller than the viewport makes its slot taller
    layout.setManualZoom(4.0);
    const band = layout.rowBand(1);
    try std.testing.expectApproxEqAbs(layout.page_rects[1].height + 2 * OUTER_PADDING, band.bottom - band.top, 1e-6);
    try std.testing.expectApproxEqAbs(band.top + OUTER_PADDING, layout.page_rects[1].y, 1e-6);
}
