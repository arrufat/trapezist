//! A preview beside a tool dialog's settings, filling most of the window

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const tools = @import("../tools.zig");
const Document = @import("core").Document;

/// Most of the window, for a larger preview; narrow windows stack it, as `besideSettings` sets
fn fitToWindow(d: tools.Dialog, parent: *c.GtkWidget) void {
    const w = c.gtk_widget_get_width(parent);
    const h = c.gtk_widget_get_height(parent);
    if (w <= 0 or h <= 0) return;
    c.adw_dialog_set_content_width(d.dialog, std.math.clamp(@divTrunc(w * 85, 100), 360, 1400));
    c.adw_dialog_set_content_height(d.dialog, std.math.clamp(@divTrunc(h * 85, 100), 400, 1100));
}

pub const Preview = struct {
    area: *c.GtkWidget,
    slider: *c.GtkWidget,
    /// The shown page's file, when there are several
    name: *c.GtkWidget,
    prev: *c.GtkWidget,
    next: *c.GtkWidget,
    label: *c.GtkWidget,
    /// Shown by `show`, which back and forward step from
    index: usize = 0,
    count: usize = 1,
    /// Set while the slider follows the preview, so it doesn't move it back
    sliding: bool = false,
    /// The first file, opened by `openFirst`, owned
    doc: ?*Document = null,

    pub fn deinit(self: *Preview) void {
        if (self.doc) |d| d.deinit();
        self.doc = null;
    }

    /// Fewer than this step through with the buttons alone
    const SLIDER_MIN = 10;

    /// `S` has this as its `preview` field; the buttons and slider call `goTo` with an
    /// index, which then calls `show`, and `draw` draws the area
    pub fn connect(
        self: *Preview,
        comptime S: type,
        state: *S,
        comptime goTo: fn (*S, usize) void,
        draw: c.GtkDrawingAreaDrawFunc,
    ) void {
        const Nav = struct {
            fn onPrev(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
                const s = ui.cast(*S, data.?);
                goTo(s, s.preview.index -| 1);
            }
            fn onNext(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
                const s = ui.cast(*S, data.?);
                goTo(s, @min(s.preview.index + 1, s.preview.count -| 1));
            }
            fn onSlide(range: *c.GtkRange, data: ?*anyopaque) callconv(.c) void {
                const s = ui.cast(*S, data.?);
                if (s.preview.sliding) return;
                goTo(s, @intFromFloat(@max(0, @round(c.gtk_range_get_value(range)))));
            }
        };
        ui.connect(self.prev, "clicked", &Nav.onPrev, state);
        ui.connect(self.next, "clicked", &Nav.onNext, state);
        ui.connect(self.slider, "value-changed", &Nav.onSlide, state);
        c.gtk_drawing_area_set_draw_func(ui.cast(*c.GtkDrawingArea, self.area), draw, state, null);
    }

    /// At `index` of `count`, labelled `label`, and drawn again
    pub fn show(self: *Preview, label: [*:0]const u8, index: usize, count: usize) void {
        self.index = index;
        self.count = count;
        c.gtk_label_set_text(ui.cast(*c.GtkLabel, self.label), label);
        c.gtk_widget_set_sensitive(self.prev, @intFromBool(index > 0));
        c.gtk_widget_set_sensitive(self.next, @intFromBool(index + 1 < count));
        c.gtk_widget_set_visible(self.slider, @intFromBool(count >= SLIDER_MIN));
        self.sliding = true;
        defer self.sliding = false;
        const range = ui.cast(*c.GtkRange, self.slider);
        c.gtk_range_set_range(range, 0, @floatFromInt(@max(count, 2) - 1));
        c.gtk_range_set_value(range, @floatFromInt(index));
        c.gtk_widget_queue_draw(self.area);
    }

    /// Page `index` of `doc`, or its last, labelled "Page N"; the index shown
    pub fn showPage(self: *Preview, index: usize) usize {
        const pages = if (self.doc) |d| @max(1, d.pageCount()) else 1;
        const i = @min(index, pages - 1);
        var buf: [64]u8 = undefined;
        self.show(i18n.print(&buf, tr("Page %d"), .{@as(c_int, @intCast(i + 1))}).ptr, i, pages);
        return i;
    }

    /// The first of `paths`, opened with `password` for the preview, kept in `doc`; its
    /// name shown when there are several
    pub fn openFirst(self: *Preview, allocator: std.mem.Allocator, io: std.Io, paths: []const [:0]const u8, password: ?[:0]const u8) void {
        if (paths.len == 0) return;
        if (paths.len > 1) {
            c.gtk_label_set_text(ui.cast(*c.GtkLabel, self.name), ui.basename(paths[0]).ptr);
            c.gtk_widget_set_visible(self.name, 1);
        }
        var err_buf: [256]u8 = undefined;
        self.doc = Document.open(allocator, io, paths[0], password, &err_buf) catch null;
    }
};

/// A sheet `width` by `height` fitted in the area, in its pixels; `fit` scales to them
pub const Sheet = struct { x: f64, y: f64, w: f64, h: f64, fit: f64 };

/// Fit a sheet in the `width` by `height` area and draw it blank, with an edge against
/// the dialog; null if there is no room
pub fn drawSheet(cr: *c.cairo_t, width: c_int, height: c_int, sheet_w: f64, sheet_h: f64) ?Sheet {
    const pad = 8.0;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const fit = @min((w - 2 * pad) / sheet_w, (h - 2 * pad) / sheet_h);
    if (fit <= 0) return null;
    const sw = sheet_w * fit;
    const sh = sheet_h * fit;
    const s: Sheet = .{ .x = @round((w - sw) / 2), .y = @round((h - sh) / 2), .w = sw, .h = sh, .fit = fit };
    c.cairo_rectangle(cr, s.x - 1, s.y - 1, sw + 2, sh + 2);
    c.cairo_set_source_rgba(cr, 0, 0, 0, 0.2);
    c.cairo_fill(cr);
    c.cairo_rectangle(cr, s.x, s.y, sw, sh);
    c.cairo_set_source_rgb(cr, 1, 1, 1);
    c.cairo_fill(cr);
    return s;
}

/// Device pixels per area pixel
pub fn scaleFactor(area: ?*c.GtkDrawingArea) f64 {
    return @floatFromInt(@max(1, c.gtk_widget_get_scale_factor(ui.cast(*c.GtkWidget, area.?))));
}

/// A page rendered for the preview, kept while it is shown
pub const Page = struct {
    pix: Document.RenderedPixmap,
    surface: *c.cairo_surface_t,

    /// `page` at `scale`, in device pixels; null if cairo can't take MuPDF's rows as they are
    pub fn render(doc: *Document, page: usize, scale: f64) ?Page {
        const pix = doc.renderPageForPrint(page, @floatCast(scale), 0) orelse return null;
        if (pix.stride != c.cairo_format_stride_for_width(c.CAIRO_FORMAT_RGB24, pix.width)) {
            pix.deinit();
            return null;
        }
        const surface = c.cairo_image_surface_create_for_data(pix.samples, c.CAIRO_FORMAT_RGB24, pix.width, pix.height, pix.stride) orelse {
            pix.deinit();
            return null;
        };
        return .{ .pix = pix, .surface = surface };
    }

    pub fn deinit(self: Page) void {
        c.cairo_surface_destroy(self.surface);
        self.pix.deinit();
    }

    /// At (`x`, `y`), in an area of `sf` device pixels per pixel
    pub fn paint(self: Page, cr: *c.cairo_t, x: f64, y: f64, sf: f64) void {
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        c.cairo_translate(cr, x, y);
        c.cairo_scale(cr, 1 / sf, 1 / sf);
        c.cairo_set_source_surface(cr, self.surface, 0, 0);
        c.cairo_paint(cr);
    }
};

/// A page as it will look, left of the settings; above them in a narrow window. Back and
/// forward step through the pages, and a slider, shown by the caller, moves through many.
pub fn besideSettings(d: tools.Dialog, parent: *c.GtkWidget) Preview {
    const toolbar = ui.cast(*c.AdwToolbarView, c.adw_dialog_get_child(d.dialog));
    const page = ui.cast(*c.GtkWidget, d.page);
    _ = c.g_object_ref(page);
    defer c.g_object_unref(page);
    c.adw_toolbar_view_set_content(toolbar, null);

    const preview = c.gtk_drawing_area_new();
    const area = ui.cast(*c.GtkDrawingArea, preview);
    c.gtk_drawing_area_set_content_width(area, 300);
    c.gtk_drawing_area_set_content_height(area, 220);
    c.gtk_widget_set_vexpand(preview, 1);

    // Through the chosen pages, by their place among them
    const slider = c.gtk_scale_new_with_range(c.GTK_ORIENTATION_HORIZONTAL, 0, 1, 1);
    c.gtk_scale_set_draw_value(ui.cast(*c.GtkScale, slider), 0);
    c.gtk_range_set_round_digits(ui.cast(*c.GtkRange, slider), 0);
    c.gtk_widget_set_tooltip_text(slider, tr("Previewed Page"));

    const name = c.gtk_label_new(null);
    c.gtk_label_set_ellipsize(ui.cast(*c.GtkLabel, name), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_widget_add_css_class(name, "dim-label");
    c.gtk_widget_set_visible(name, 0);

    const nav = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_set_halign(nav, c.GTK_ALIGN_CENTER);
    const prev = ui.iconButton("go-previous-symbolic", tr("Previous Page"), &.{ "flat", "circular" });
    const label = c.gtk_label_new(null);
    c.gtk_widget_add_css_class(label, "numeric");
    c.gtk_widget_set_size_request(label, 80, -1);
    const next = ui.iconButton("go-next-symbolic", tr("Next Page"), &.{ "flat", "circular" });
    c.gtk_box_append(ui.cast(*c.GtkBox, nav), prev);
    c.gtk_box_append(ui.cast(*c.GtkBox, nav), label);
    c.gtk_box_append(ui.cast(*c.GtkBox, nav), next);

    const column = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_set_margin_start(column, 12);
    c.gtk_widget_set_margin_top(column, 12);
    c.gtk_widget_set_margin_bottom(column, 12);
    c.gtk_box_append(ui.cast(*c.GtkBox, column), preview);
    c.gtk_box_append(ui.cast(*c.GtkBox, column), slider);
    c.gtk_box_append(ui.cast(*c.GtkBox, column), name);
    c.gtk_box_append(ui.cast(*c.GtkBox, column), nav);

    // Halves, so the preview grows with the dialog
    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_box_set_homogeneous(ui.cast(*c.GtkBox, box), 1);
    c.gtk_widget_set_hexpand(column, 1);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), column);
    c.gtk_widget_set_hexpand(page, 1);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), page);
    c.adw_toolbar_view_set_content(toolbar, box);
    // The dialog's own width, not its content's, so it narrows with the window and
    // the breakpoint below can tell
    const wide: c_int = 800;
    c.gtk_widget_set_size_request(ui.cast(*c.GtkWidget, toolbar), 360, -1);
    // The breakpoint below needs one
    c.gtk_widget_set_size_request(ui.cast(*c.GtkWidget, d.dialog), 360, 400);
    c.adw_dialog_set_follows_content_size(d.dialog, 0);
    c.adw_dialog_set_content_width(d.dialog, wide);

    // Narrow: stacked
    const bp = c.adw_breakpoint_new(c.adw_breakpoint_condition_new_length(c.ADW_BREAKPOINT_CONDITION_MAX_WIDTH, 640, c.ADW_LENGTH_UNIT_SP));
    var vertical = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&vertical, c.gtk_orientation_get_type());
    defer c.g_value_unset(&vertical);
    c.g_value_set_enum(&vertical, c.GTK_ORIENTATION_VERTICAL);
    c.adw_breakpoint_add_setter(bp, ui.cast(*c.GObject, box), "orientation", &vertical);
    var margin = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&margin, c.G_TYPE_INT);
    defer c.g_value_unset(&margin);
    c.g_value_set_int(&margin, 12);
    c.adw_breakpoint_add_setter(bp, ui.cast(*c.GObject, column), "margin-end", &margin);
    c.adw_dialog_add_breakpoint(d.dialog, bp);
    fitToWindow(d, parent);
    return .{ .area = preview, .slider = slider, .name = name, .prev = prev, .next = next, .label = label };
}

/// One page rendered for the preview, kept while it stays the one shown at that width
pub const Cached = struct {
    page: usize = 0,
    px: c_int = 0,
    rendered: ?Page = null,

    /// `page` at `scale`, `px` device pixels wide, rendered again only if either changed
    pub fn get(self: *Cached, doc: *Document, page: usize, scale: f64, px: c_int) ?Page {
        if (self.rendered) |r| if (self.page == page and self.px == px) return r;
        self.deinit();
        self.rendered = Page.render(doc, page, scale) orelse return null;
        self.page = page;
        self.px = px;
        return self.rendered;
    }

    pub fn deinit(self: *Cached) void {
        if (self.rendered) |r| r.deinit();
        self.rendered = null;
    }
};

/// Page `index` of `doc`, or its last, fitted in the area and drawn, rendered through
/// `cached`; where, or null if there is no room or no page
pub fn drawPage(cr: *c.cairo_t, area: ?*c.GtkDrawingArea, width: c_int, height: c_int, doc: *Document, index: usize, cached: *Cached) ?Sheet {
    if (doc.pageCount() == 0) return null;
    const page = @min(index, doc.pageCount() - 1);
    const size = doc.page_sizes[page];
    const at = drawSheet(cr, width, height, size.width, size.height) orelse return null;
    const sf = scaleFactor(area);
    if (cached.get(doc, page, at.fit * sf, @intFromFloat(@round(at.w * sf)))) |p| p.paint(cr, at.x, at.y, sf);
    return at;
}

/// Pieces of a sheet drawn at `at`, each x0, y0, x1, y1 in its points from the top left:
/// where they overlap shaded, their edges dashed, and each labelled in its middle with
/// `labels`, or numbered from 1
pub fn drawPieces(cr: *c.cairo_t, at: Sheet, pieces: []const [4]f32, labels: ?[]const [:0]const u8) void {
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, at.x, at.y, at.w, at.h);
    c.cairo_clip(cr);
    const Px = struct {
        fn rect(s: Sheet, p: [4]f32) [4]f64 {
            return .{ s.x + p[0] * s.fit, s.y + p[1] * s.fit, s.x + p[2] * s.fit, s.y + p[3] * s.fit };
        }
    };

    // Overlaps, as one path so where several meet is no darker
    c.cairo_set_fill_rule(cr, c.CAIRO_FILL_RULE_WINDING);
    var shaded = false;
    for (pieces, 0..) |a, i| for (pieces[i + 1 ..]) |b| {
        const x0 = @max(a[0], b[0]);
        const y0 = @max(a[1], b[1]);
        const x1 = @min(a[2], b[2]);
        const y1 = @min(a[3], b[3]);
        if (x1 - x0 < 0.01 or y1 - y0 < 0.01) continue;
        const r = Px.rect(at, .{ x0, y0, x1, y1 });
        c.cairo_rectangle(cr, r[0], r[1], r[2] - r[0], r[3] - r[1]);
        shaded = true;
    };
    if (shaded) {
        c.cairo_set_source_rgba(cr, 0.21, 0.52, 0.89, 0.22);
        c.cairo_fill(cr);
    }

    const dash = [_]f64{ 6, 4 };
    c.cairo_set_dash(cr, &dash, dash.len, 0);
    c.cairo_set_line_width(cr, 1.5);
    c.cairo_set_source_rgba(cr, 0.11, 0.44, 0.85, 0.9);
    for (pieces) |p| {
        const r = Px.rect(at, p);
        c.cairo_rectangle(cr, r[0], r[1], r[2] - r[0], r[3] - r[1]);
    }
    c.cairo_stroke(cr);
    c.cairo_set_dash(cr, null, 0, 0);

    c.cairo_select_font_face(cr, "sans-serif", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
    for (pieces, 0..) |p, i| {
        var buf: [16]u8 = undefined;
        const label = if (labels) |l| l[i] else std.fmt.bufPrintSentinel(&buf, "{d}", .{i + 1}, 0) catch unreachable;
        const r = Px.rect(at, p);
        const radius = std.math.clamp(@min(r[2] - r[0], r[3] - r[1]) * 0.22, 6.0, 14.0);
        c.cairo_set_font_size(cr, radius * 1.1);
        var ext: c.cairo_text_extents_t = undefined;
        c.cairo_text_extents(cr, label.ptr, &ext);
        const half = @max(radius, ext.width / 2 + radius * 0.6);
        const cx = (r[0] + r[2]) / 2;
        const cy = (r[1] + r[3]) / 2;
        // A circle, or a pill for longer labels
        c.cairo_new_sub_path(cr);
        c.cairo_arc(cr, cx - half + radius, cy, radius, std.math.pi / 2.0, 3 * std.math.pi / 2.0);
        c.cairo_arc(cr, cx + half - radius, cy, radius, -std.math.pi / 2.0, std.math.pi / 2.0);
        c.cairo_close_path(cr);
        c.cairo_set_source_rgba(cr, 0.11, 0.44, 0.85, 0.85);
        c.cairo_fill(cr);
        c.cairo_set_source_rgb(cr, 1, 1, 1);
        c.cairo_move_to(cr, cx - ext.width / 2 - ext.x_bearing, cy - ext.height / 2 - ext.y_bearing);
        c.cairo_show_text(cr, label.ptr);
    }
}
