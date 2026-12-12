//! What the document says of its annotations and form fields

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const SelectionRect = @import("../geometry.zig").RectPt;

/// Values match MuPDF's `enum pdf_annot_type`
pub const AnnotType = enum(c_int) {
    unknown = mc.PDF_ANNOT_UNKNOWN,
    /// Sticky note (PDF's Text)
    note = mc.PDF_ANNOT_TEXT,
    free_text = mc.PDF_ANNOT_FREE_TEXT,
    line = mc.PDF_ANNOT_LINE,
    square = mc.PDF_ANNOT_SQUARE,
    circle = mc.PDF_ANNOT_CIRCLE,
    polygon = mc.PDF_ANNOT_POLYGON,
    polyline = mc.PDF_ANNOT_POLY_LINE,
    highlight = mc.PDF_ANNOT_HIGHLIGHT,
    underline = mc.PDF_ANNOT_UNDERLINE,
    squiggly = mc.PDF_ANNOT_SQUIGGLY,
    strike_out = mc.PDF_ANNOT_STRIKE_OUT,
    /// Marked for redaction, not yet applied
    redact = mc.PDF_ANNOT_REDACT,
    /// Image or rubber stamp
    stamp = mc.PDF_ANNOT_STAMP,
    /// Insertion point; its text is what to insert
    caret = mc.PDF_ANNOT_CARET,
    ink = mc.PDF_ANNOT_INK,
    file_attachment = mc.PDF_ANNOT_FILE_ATTACHMENT,
    widget = mc.PDF_ANNOT_WIDGET,
    _,

    /// Groups of types edited alike
    pub const Kind = enum { other, markup, free_text, ink, widget, redact, stamp, note, caret, shape, attachment };

    /// Whether `t` has its own border width
    pub fn stroked(t: c_int) bool {
        const k = @as(AnnotType, @fromBackingInt(@intCast(t))).kind();
        return k == .shape or k == .ink;
    }

    pub fn kind(self: AnnotType) Kind {
        return switch (self) {
            .highlight, .underline, .squiggly, .strike_out => .markup,
            .line, .square, .circle, .polygon, .polyline => .shape,
            .free_text => .free_text,
            .ink => .ink,
            .widget => .widget,
            .redact => .redact,
            .stamp => .stamp,
            .note => .note,
            .caret => .caret,
            .file_attachment => .attachment,
            else => .other,
        };
    }

    /// Each level allows those before it
    pub const Drag = enum { none, move, resize, stretch, turn };

    /// Free text resizes with its font; ellipses keep an upright box; rectangles become
    /// polygons when turned
    pub fn can(self: AnnotType, drag: Drag) bool {
        const most: Drag = switch (self) {
            .note, .caret, .file_attachment => .move,
            .free_text => .resize,
            .circle, .widget => .stretch,
            .stamp, .ink, .line, .square, .polygon, .polyline => .turn,
            else => .none,
        };
        return @backingInt(drag) <= @backingInt(most);
    }
};

/// In toolbar order
pub const Shape = enum(u8) {
    arrow,
    rectangle,
    ellipse,
    /// Placed corner by corner with `addPolygon`
    polygon,
};

pub const WidgetType = enum {
    none,
    text,
    checkbox,
    radiobutton,
    /// A drop-down or list box
    choice,
    /// A signature field not yet signed, and one signed
    signature,
    signed,
    other,
};

/// The kinds of form field that can be added
pub const FieldKind = enum(u8) { text, checkbox, radio, dropdown, signature };

/// What a form field says of itself, beyond its value. `name` and `tooltip` are owned
/// by whoever read them; free with `freeFieldProps`.
pub const FieldProps = struct {
    name: [:0]const u8,
    /// Shown by readers on hovering it; empty for none
    tooltip: [:0]const u8,
    read_only: bool = false,
    required: bool = false,
    /// Text fields only
    multiline: bool = false,
    /// Radio buttons only: what its group stores when it is chosen
    value: [:0]const u8 = "",
};

pub fn freeFieldProps(allocator: Allocator, props: FieldProps) void {
    allocator.free(props.name);
    allocator.free(props.tooltip);
    allocator.free(props.value);
}

/// An entry of a choice field: what it shows, and what choosing it stores
pub const ChoiceOption = struct {
    label: [:0]const u8,
    value: [:0]const u8,
};

pub fn freeChoiceOptions(allocator: Allocator, options: []const ChoiceOption) void {
    for (options) |o| {
        allocator.free(o.label);
        allocator.free(o.value);
    }
    allocator.free(options);
}

pub const PageAnnot = struct {
    obj_num: i32,
    annot_type: AnnotType,
    widget_type: WidgetType,
    is_readonly: bool,
    rect: SelectionRect,
    color: [3]f32,
    /// Free text's text size, or a form field's (0 when sized to fit)
    font_size: f32,
    font_name: [16]u8 = @splat(0),
    /// Ink or shape stroke width, in points
    border_width: f32 = 0.0,
    contents: ?[:0]u8,
    author: ?[:0]u8 = null,
    /// Unix seconds; 0 if unknown
    modified: i64 = 0,
    /// Parent object number for replies; 0 otherwise
    in_reply_to: i32 = 0,
    /// Whether `color` is set, rather than a default
    has_color: bool = false,
};

pub fn freePageAnnots(allocator: Allocator, annots: []PageAnnot) void {
    for (annots) |a| {
        if (a.contents) |s| allocator.free(s);
        if (a.author) |s| allocator.free(s);
    }
    if (annots.len > 0) allocator.free(annots);
}

pub const AnnotRef = struct {
    page_index: usize,
    obj_num: i32,

    pub fn eql(a: AnnotRef, b: AnnotRef) bool {
        return a.page_index == b.page_index and a.obj_num == b.obj_num;
    }
};
