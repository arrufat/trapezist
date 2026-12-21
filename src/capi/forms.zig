//! Interactive form widget, field property, and FDF/XFDF form-data C API exports.

const std = @import("std");
const common = @import("common.zig");
const Document = common.Document;
const Status = common.Status;
const Rect = common.Rect;
const BlockBuilder = common.BlockBuilder;
const allocator = common.allocator;

pub const ChoiceOption = extern struct {
    label: [*:0]const u8,
    export_value: [*:0]const u8,
};

pub const FieldProps = extern struct {
    name: [*:0]const u8,
    tooltip: [*:0]const u8,
    value: [*:0]const u8,
    options: ?[*]const ChoiceOption,
    option_count: i32,
    read_only: bool,
    required: bool,
    multiline: bool,
};

pub export fn tpz_toggle_widget(doc: *Document, page: i32, id: i32) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    doc.toggleWidget(i, id) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_set_text_widget_value(doc: *Document, page: i32, id: i32, text: [*:0]const u8) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    doc.setTextWidgetValue(i, id, std.mem.span(text)) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_add_field(doc: *Document, page: i32, kind: i32, x0: f32, y0: f32, x1: f32, y1: f32, join: i32, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const k = std.enums.fromInt(Document.FieldKind, kind) orelse return .invalid_argument;
    const r: Rect = .{ .x0 = @min(x0, x1), .y0 = @min(y0, y1), .x1 = @max(x0, x1), .y1 = @max(y0, y1) };
    if (!(r.x1 > r.x0 and r.y1 > r.y0)) return .invalid_argument;
    id.* = doc.addField(i, k, r, if (join > 0) join else null) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_field_props(doc: *Document, page: i32, id: i32, out: *?*FieldProps) Status {
    out.* = null;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const p = doc.fieldProps(allocator, i, id) catch |e| return common.failed(e, .read_failed);
    defer Document.freeFieldProps(allocator, p);
    const opts: []Document.ChoiceOption = doc.choiceOptions(allocator, i, id) catch &.{};
    defer if (opts.len > 0) Document.freeChoiceOptions(allocator, opts);

    var builder: BlockBuilder(FieldProps) = .{};
    builder.addArray(ChoiceOption, opts.len);
    builder.addStr(p.name);
    builder.addStr(p.tooltip);
    builder.addStr(p.value);
    for (opts) |o| {
        builder.addStr(o.label);
        builder.addStr(o.value);
    }
    var block = builder.build(1) orelse return .out_of_memory;
    const opt_slice: []ChoiceOption = if (opts.len > 0) block.take(ChoiceOption, opts.len) else &.{};
    for (opts, opt_slice) |o, *dst| dst.* = .{
        .label = block.string(o.label),
        .export_value = block.string(o.value),
    };
    block.items[0] = .{
        .name = block.string(p.name),
        .tooltip = block.string(p.tooltip),
        .value = block.string(p.value),
        .options = if (opt_slice.len > 0) opt_slice.ptr else null,
        .option_count = @intCast(opts.len),
        .read_only = p.read_only,
        .required = p.required,
        .multiline = p.multiline,
    };
    out.* = &block.items[0];
    return .ok;
}

pub export fn tpz_set_field_props(doc: *Document, page: i32, id: i32, props: ?*const FieldProps, has_options: bool) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const p = props orelse return .invalid_argument;
    const fp: Document.FieldProps = .{
        .name = std.mem.span(p.name),
        .tooltip = std.mem.span(p.tooltip),
        .value = std.mem.span(p.value),
        .read_only = p.read_only,
        .required = p.required,
        .multiline = p.multiline,
    };
    var opt_list: ?[]Document.ChoiceOption = null;
    defer if (opt_list) |ol| allocator.free(ol);
    if (has_options) {
        if (p.option_count < 0) return .invalid_argument;
        const n: usize = @intCast(p.option_count);
        const list = allocator.alloc(Document.ChoiceOption, n) catch return .out_of_memory;
        if (n > 0) {
            const src = (p.options orelse {
                allocator.free(list);
                return .invalid_argument;
            })[0..n];
            for (src, list) |s, *d| d.* = .{
                .label = std.mem.span(s.label),
                .value = std.mem.span(s.export_value),
            };
        }
        opt_list = list;
    }
    doc.setFieldProps(i, id, fp, opt_list) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_has_form_fields(doc: *Document) bool {
    return doc.isPdf() and doc.hasFormFields();
}

pub export fn tpz_export_form_data(doc: *Document, format: i32, pdf_name: ?[*:0]const u8, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    if (!doc.isPdf()) return .not_pdf;
    const fmt = std.enums.fromInt(Document.FormData.Format, format) orelse return .invalid_argument;
    const name: []const u8 = if (pdf_name) |n| std.mem.span(n) else "document.pdf";
    const bytes = doc.exportFormData(allocator, fmt, name) catch |e| return common.failed(e, .read_failed);
    common.setBytesOut(bytes, out, len);
    return .ok;
}

pub export fn tpz_import_form_data(doc: *Document, data: ?[*]const u8, len: usize, filled: *i32) Status {
    filled.* = 0;
    if (!doc.isPdf()) return .not_pdf;
    const d = data orelse return .invalid_argument;
    if (len == 0) return .invalid_argument;
    const res = doc.importFormData(d[0..len]) catch |e| return common.editFailed(e);
    filled.* = @intCast(res.filled);
    return .ok;
}
