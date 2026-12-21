//! AcroForm field creation, property/option editing, and widget lifecycle helpers.
//! MuPDF provides `pdf_create_signature_widget` only, so non-signature form dictionaries
//! and `/Opt`/`/Ff`/`/T`/`/TU` mutations are built directly.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const name = mupdf.pdfName;
const Document = @import("../Document.zig");
const Edit = @import("Edit.zig");
const FormData = @import("FormData.zig");

const Rect = mc.fz_rect;
const Matrix = mc.fz_matrix;
const Annot = mc.pdf_annot;
const Page = mc.pdf_page;
const Obj = mc.pdf_obj;
const Error = Edit.Error;

const ff_read_only: i64 = mc.PDF_FIELD_IS_READ_ONLY;
const ff_required: i64 = mc.PDF_FIELD_IS_REQUIRED;
const ff_multiline: i64 = mc.PDF_TX_FIELD_IS_MULTILINE;
const ff_no_toggle_to_off: i64 = mc.PDF_BTN_FIELD_IS_NO_TOGGLE_TO_OFF;
const ff_radio: i64 = mc.PDF_BTN_FIELD_IS_RADIO;
const ff_combo: i64 = mc.PDF_CH_FIELD_IS_COMBO;

/// Returns `/Root/AcroForm/Fields`, creating the dictionary and array if absent.
pub fn formFields(ed: Edit) mupdf.Error!*Obj {
    const root = (try mupdf.get(ed.fz, try ed.call(.pdf_trailer, .{ed.pdf}), "Root")) orelse return ed.fail("No document catalog");
    const form = try mupdf.get(ed.fz, root, "AcroForm") orelse try ed.call(.pdf_dict_put_dict, .{ root, name("AcroForm"), @as(c_int, 1) });
    return try mupdf.get(ed.fz, form, "Fields") orelse (try ed.call(.pdf_dict_put_array, .{ form, name("Fields"), @as(c_int, 1) })).?;
}

fn putGray(ed: Edit, dict: *Obj, comptime key: []const u8, level: f32) mupdf.Error!void {
    const a = (try ed.call(.pdf_dict_put_array, .{ dict, name(key), @as(c_int, 1) })).?;
    try ed.call(.pdf_array_push_real, .{ a, level });
}

fn fieldFontSize(height: f32) f32 {
    return std.math.clamp(@floor((height - 2.0) * 0.7), 4.0, 12.0);
}

/// Toggles or updates a form widget value. Returns true if the field has sibling widgets
/// that may span other pages.
pub fn editFieldValue(ed: Edit, page_index: usize, obj_num: i32, fields: Edit.Fields, spec: Edit.AnnotSpec) Error!bool {
    try ed.editAnnot(page_index, obj_num, fields, spec);
    const page = try ed.loadPage(ed.pdf, page_index);
    defer ed.dropPage(page);
    const obj = mc.pdf_annot_obj(ed.fz, try ed.findAnnot(page, obj_num)).?;
    return redrawShared(ed, try mupdf.fieldOf(ed.fz, obj));
}

fn redrawShared(ed: Edit, field: *Obj) Error!bool {
    if (try mupdf.arrayLen(ed.fz, try mupdf.get(ed.fz, field, "Kids")) <= 1) return false;
    try mupdf.redrawWidgets(ed.fz, ed.pdf, field, false);
    return true;
}

/// Creates a form field widget of `kind` inside `rect` on `page_index`. For `.radio`,
/// `join` optionally specifies an existing radio widget on the page whose group to join.
/// Returns the new widget's PDF object number.
pub fn addField(ed: Edit, page_index: usize, kind: Document.FieldKind, rect: Rect, join: ?i32) Error!i32 {
    const Sign = @import("Sign.zig");
    const page = try ed.loadPage(ed.pdf, page_index);
    defer ed.dropPage(page);
    if (kind == .signature) {
        const annot = try Sign.addSignatureField(ed, page, rect, false);
        defer mc.pdf_drop_annot(ed.fz, annot);
        try ed.call(.pdf_update_annot, .{annot});
        return ed.objNum(annot);
    }
    const group: ?*Obj = if (kind == .radio) try radioGroup(ed, page, join) else null;
    defer if (group) |g| mc.pdf_drop_obj(ed.fz, g);
    // Avoid createAnnot: on widgets /T is the field name, not the annotation author.
    const annot: *Annot = (try ed.call(.pdf_create_annot, .{ page, mc.PDF_ANNOT_WIDGET })).?;
    defer mc.pdf_drop_annot(ed.fz, annot);
    const obj = mc.pdf_annot_obj(ed.fz, annot);

    if (group == null) {
        var buf: [128:0]u8 = @splat(0);
        const field_name = try newFieldName(ed, switch (kind) {
            .text => "Text",
            .checkbox => "Check",
            .radio, .signature => unreachable,
            .dropdown => "Choice",
        }, obj, &buf);
        try ed.call(.pdf_dict_put_text_string, .{ obj, name("T"), field_name.ptr });
        try ed.call(.pdf_array_push, .{ try formFields(ed), obj });
    }

    try ed.call(.pdf_set_annot_rect, .{ annot, rect });
    // Explicit point size avoids MuPDF's auto-sizing stretching single lines to the full box height.
    var da: [32:0]u8 = @splat(0);
    _ = std.fmt.bufPrint(&da, "/Helv {d} Tf 0 g", .{switch (kind) {
        .checkbox, .radio => 0,
        .text, .dropdown => fieldFontSize(rect.y1 - rect.y0),
        .signature => unreachable,
    }}) catch unreachable;
    try ed.call(.pdf_dict_put_text_string, .{ obj, name("DA"), &da });
    const mk = (try ed.call(.pdf_dict_put_dict, .{ obj, name("MK"), @as(c_int, 2) })).?;
    try putGray(ed, mk, "BC", 0);
    try putGray(ed, mk, "BG", 1);
    try mupdf.turnWithPage(ed.fz, page, obj);
    const bs = (try ed.call(.pdf_dict_put_dict, .{ obj, name("BS"), @as(c_int, 2) })).?;
    try ed.call(.pdf_dict_put_int, .{ bs, name("W"), @as(i64, 1) });
    try ed.call(.pdf_dict_put, .{ bs, name("S"), name("S") });
    switch (kind) {
        .text => try ed.call(.pdf_dict_put, .{ obj, name("FT"), name("Tx") }),
        .checkbox => {
            try ed.call(.pdf_dict_put, .{ obj, name("FT"), name("Btn") });
            try ed.call(.pdf_dict_put, .{ obj, name("V"), name("Off") });
            try ed.call(.pdf_dict_put, .{ obj, name("AS"), name("Off") });
        },
        .radio => try joinRadioGroup(ed, annot, group.?),
        .dropdown => {
            try ed.call(.pdf_dict_put, .{ obj, name("FT"), name("Ch") });
            try ed.call(.pdf_dict_put_int, .{ obj, name("Ff"), ff_combo });
            _ = try ed.call(.pdf_dict_put_array, .{ obj, name("Opt"), @as(c_int, 0) });
        },
        .signature => unreachable,
    }
    try ed.call(.pdf_update_annot, .{annot});
    return ed.objNum(annot);
}

fn radioGroup(ed: Edit, page: *Page, join: ?i32) Error!*Obj {
    if (join) |j| if (mupdf.findAnnot(ed.fz, page, j)) |a| {
        const parent = try mupdf.get(ed.fz, mc.pdf_annot_obj(ed.fz, a), "Parent");
        if (parent) |p| if (try ed.call(.pdf_field_flags, .{p}) & ff_radio != 0) return mc.pdf_keep_obj(ed.fz, p).?;
    };
    var buf: [128:0]u8 = @splat(0);
    return newRadioGroup(ed, try newFieldName(ed, "Radio", null, &buf));
}

/// Allocates the first unused numbered field name `<prefix>0`, `<prefix>1`, ... in `buf`,
/// checking both `/AcroForm/Fields` and page widget annotations (unlike `pdf_create_field_name`).
pub fn newFieldName(ed: Edit, prefix: []const u8, skip: ?*Obj, buf: *[128:0]u8) Error![:0]const u8 {
    var taken = try fieldNames(ed, skip);
    defer freeFieldNames(ed.allocator, &taken);
    var first: [32]u8 = undefined;
    return freeFieldName(&taken, std.fmt.bufPrint(&first, "{s}0", .{prefix}) catch unreachable, prefix, buf);
}

fn newRadioGroup(ed: Edit, group_name: [*:0]const u8) Error!*Obj {
    const dict = (try ed.call(.pdf_new_dict, .{ ed.pdf, @as(c_int, 5) })).?;
    defer mc.pdf_drop_obj(ed.fz, dict);
    try ed.call(.pdf_dict_put_text_string, .{ dict, name("T"), group_name });
    try ed.call(.pdf_dict_put, .{ dict, name("FT"), name("Btn") });
    try ed.call(.pdf_dict_put_int, .{ dict, name("Ff"), ff_radio | ff_no_toggle_to_off });
    try ed.call(.pdf_dict_put, .{ dict, name("V"), name("Off") });
    _ = try ed.call(.pdf_dict_put_array, .{ dict, name("Kids"), @as(c_int, 2) });
    const group = (try ed.call(.pdf_add_object, .{ ed.pdf, dict })).?;
    errdefer mc.pdf_drop_obj(ed.fz, group);
    try ed.call(.pdf_array_push, .{ try formFields(ed), group });
    return group;
}

fn joinRadioGroup(ed: Edit, annot: *Annot, group: *Obj) Error!void {
    const obj = mc.pdf_annot_obj(ed.fz, annot);
    try ed.call(.pdf_dict_put, .{ obj, name("Parent"), group });
    const kids = try mupdf.get(ed.fz, group, "Kids") orelse (try ed.call(.pdf_dict_put_array, .{ group, name("Kids"), @as(c_int, 1) })).?;
    try ed.call(.pdf_array_push, .{ kids, obj });
    var value: [32:0]u8 = @splat(0);
    try setOnState(ed, annot, try newOnState(ed, group, &value), false);
}

/// Inheritable field keys copied when detaching a widget onto the clipboard (PDF 32000 tables 220 & 222).
const inherited_field_keys = .{ "FT", "Ff", "DA", "Q", "Opt", "MaxLen", "TU" };

/// Flattens inherited field attributes onto a clipboard widget copy and strips `/V`.
pub fn standaloneField(ed: Edit, src: *Obj, dst: *Obj, map: ?*mc.pdf_graft_map) Error!void {
    const field = try mupdf.fieldOf(ed.fz, src);
    if (field != src) {
        if (try mupdf.get(ed.fz, field, "T")) |t| try ed.call(.pdf_dict_put_drop, .{ dst, name("T"), try ed.call(.pdf_graft_mapped_object, .{ map, t }) });
    }
    if (try mupdf.get(ed.fz, src, "Parent") != null) {
        inline for (inherited_field_keys) |k| if (try mupdf.get(ed.fz, dst, k) == null) {
            if (try ed.call(.pdf_dict_get_inheritable, .{ src, name(k) })) |v| {
                try ed.call(.pdf_dict_put_drop, .{ dst, name(k), try ed.call(.pdf_graft_mapped_object, .{ map, v }) });
            }
        };
    }
    try ed.call(.pdf_dict_del, .{ dst, name("V") });
}

/// Registers a pasted standalone widget into the document's AcroForm with a unique name
/// (or joins an existing radio group of the same name).
pub fn adoptField(ed: Edit, annot: *Annot) Error!void {
    const obj = mc.pdf_annot_obj(ed.fz, annot).?;
    const fields = try formFields(ed);
    const old = std.mem.span(try ed.call(.pdf_dict_get_text_string, .{ obj, name("T") }));
    var taken = try fieldNames(ed, obj);
    defer freeFieldNames(ed.allocator, &taken);
    var buf: [128:0]u8 = @splat(0);
    if (try ed.call(.pdf_widget_type, .{annot}) == mc.PDF_WIDGET_TYPE_RADIOBUTTON) {
        const same = try ed.call(.pdf_lookup_field, .{ fields, if (old.len > 0) old.ptr else "Radio" });
        const joins = same != null and try mupdf.get(ed.fz, same, "Kids") != null and try ed.call(.pdf_field_flags, .{same}) & ff_radio != 0;
        const group = if (joins) mc.pdf_keep_obj(ed.fz, same).? else try newRadioGroup(ed, try freeFieldName(&taken, old, "Radio", &buf));
        defer mc.pdf_drop_obj(ed.fz, group);
        if (!joins) {
            if (try mupdf.get(ed.fz, obj, "TU")) |tu| try ed.call(.pdf_dict_put, .{ group, name("TU"), tu });
            const kept = @as(i64, try ed.call(.pdf_field_flags, .{obj})) & (ff_read_only | ff_required);
            try ed.call(.pdf_dict_put_int, .{ group, name("Ff"), ff_radio | ff_no_toggle_to_off | kept });
        }
        inline for (.{ "T", "FT", "Ff", "TU" }) |k| try ed.call(.pdf_dict_del, .{ obj, name(k) });
        return joinRadioGroup(ed, annot, group);
    }
    try ed.call(.pdf_dict_put_text_string, .{ obj, name("T"), (try freeFieldName(&taken, old, "Field", &buf)).ptr });
    try ed.call(.pdf_array_push, .{ fields, obj });
    if (try ed.call(.pdf_widget_type, .{annot}) == mc.PDF_WIDGET_TYPE_CHECKBOX) try ed.call(.pdf_dict_put, .{ obj, name("AS"), name("Off") });
    mc.pdf_annot_request_resynthesis(ed.fz, annot);
}

/// Removes an indirect parent radio group from `/AcroForm/Fields` once its last kid is deleted.
pub fn removeEmptyRadioGroup(ed: Edit, group: *Obj) Error!void {
    if (mc.pdf_to_num(ed.fz, group) == 0) return;
    if (try mupdf.arrayLen(ed.fz, try mupdf.get(ed.fz, group, "Kids")) > 0) return;
    const fields = try formFields(ed);
    for (0..try mupdf.arrayLen(ed.fz, fields)) |i| {
        const f = try mupdf.arrayGet(ed.fz, fields, i);
        if (mc.pdf_to_num(ed.fz, f) == mc.pdf_to_num(ed.fz, group)) return ed.call(.pdf_array_delete, .{ fields, @as(c_int, @intCast(i)) });
    }
}

/// Moves a widget object directly between pages' `/Annots` arrays so its AcroForm identity stays intact.
pub fn moveWidget(ed: Edit, src_page: usize, obj_num: i32, dst_page: usize, m: Matrix) Error!i32 {
    const from = try ed.call(.pdf_lookup_page_obj, .{ ed.pdf, @as(c_int, @intCast(src_page)) });
    const to = try ed.call(.pdf_lookup_page_obj, .{ ed.pdf, @as(c_int, @intCast(dst_page)) });
    const src_annots = try mupdf.get(ed.fz, from, "Annots");
    const widget = for (0..try mupdf.arrayLen(ed.fz, src_annots)) |i| {
        const a = try mupdf.arrayGet(ed.fz, src_annots, i);
        if (mc.pdf_to_num(ed.fz, a) != obj_num) continue;
        const kept = mc.pdf_keep_obj(ed.fz, a).?;
        errdefer mc.pdf_drop_obj(ed.fz, kept);
        try ed.call(.pdf_array_delete, .{ src_annots, @as(c_int, @intCast(i)) });
        break kept;
    } else return ed.fail("No such annotation");
    defer mc.pdf_drop_obj(ed.fz, widget);
    const dst_annots = try mupdf.get(ed.fz, to, "Annots") orelse (try ed.call(.pdf_dict_put_array, .{ to, name("Annots"), @as(c_int, 1) })).?;
    try ed.call(.pdf_array_push, .{ dst_annots, widget });
    try ed.call(.pdf_dict_put, .{ widget, name("P"), to });
    try ed.call(.pdf_sync_open_pages, .{ed.pdf});
    const page = try ed.loadPage(ed.pdf, dst_page);
    defer ed.dropPage(page);
    try ed.transform(try ed.findAnnot(page, obj_num), m, 1);
    try ed.call(.pdf_update_page, .{page});
    return obj_num;
}

const FieldNames = std.StringHashMapUnmanaged(void);

fn fieldNames(ed: Edit, skip: ?*Obj) Error!FieldNames {
    var names: FieldNames = .empty;
    errdefer freeFieldNames(ed.allocator, &names);
    const fields = try formFields(ed);
    for (0..try mupdf.arrayLen(ed.fz, fields)) |i| try addFieldNames(ed, &names, try mupdf.arrayGet(ed.fz, fields, i), skip, 0);
    for (0..@intCast(try ed.call(.pdf_count_pages, .{ed.pdf}))) |p| {
        const page = try ed.call(.pdf_lookup_page_obj, .{ ed.pdf, @as(c_int, @intCast(p)) });
        const annots = try mupdf.get(ed.fz, page, "Annots");
        for (0..try mupdf.arrayLen(ed.fz, annots)) |i| {
            const a = try mupdf.arrayGet(ed.fz, annots, i);
            if (try mupdf.isName(ed.fz, try mupdf.get(ed.fz, a, "Subtype"), "Widget")) try addFieldNames(ed, &names, a, skip, 0);
        }
    }
    return names;
}

fn addFieldNames(ed: Edit, names: *FieldNames, field: ?*Obj, skip: ?*Obj, depth: usize) Error!void {
    if (field == null or depth > 32) return;
    if (skip) |s| if (mc.pdf_to_num(ed.fz, field) == mc.pdf_to_num(ed.fz, s)) return;
    const full = try ed.call(.pdf_load_field_name, .{field});
    defer mc.fz_free(ed.fz, full);
    const key = std.mem.span(full);
    if (key.len > 0 and !names.contains(key)) {
        const owned = try ed.allocator.dupe(u8, key);
        errdefer ed.allocator.free(owned);
        try names.put(ed.allocator, owned, {});
    }
    const kids = try mupdf.get(ed.fz, field, "Kids");
    for (0..try mupdf.arrayLen(ed.fz, kids)) |i| try addFieldNames(ed, names, try mupdf.arrayGet(ed.fz, kids, i), skip, depth + 1);
}

fn freeFieldNames(allocator: Allocator, names: *FieldNames) void {
    var it = names.keyIterator();
    while (it.next()) |k| allocator.free(k.*);
    names.deinit(allocator);
}

fn freeFieldName(taken: *const FieldNames, wanted: []const u8, fallback: []const u8, buf: *[128:0]u8) Error![:0]const u8 {
    const prefix = mupdf.utf8Prefix(wanted, 100);
    const base = if (prefix.len > 0) prefix else fallback;
    var digits = base.len;
    while (digits > 0 and std.ascii.isDigit(base[digits - 1])) digits -= 1;
    var n: u64 = if (digits < base.len) std.math.add(u64, std.fmt.parseInt(u64, base[digits..], 10) catch 0, 1) catch 1 else 2;
    var candidate = std.fmt.bufPrintSentinel(buf, "{s}", .{base}, 0) catch unreachable;
    while (taken.contains(candidate)) : (n += 1) {
        candidate = std.fmt.bufPrintSentinel(buf, "{s}{d}", .{ base[0..digits], n }, 0) catch unreachable;
    }
    return candidate;
}

fn newOnState(ed: Edit, group: *Obj, buf: *[32:0]u8) Error![:0]const u8 {
    const kids = try mupdf.get(ed.fz, group, "Kids");
    const count = try mupdf.arrayLen(ed.fz, kids);
    var n = count;
    while (true) : (n += 1) {
        const value = std.fmt.bufPrintSentinel(buf, "Choice{d}", .{n}, 0) catch unreachable;
        for (0..count) |i| {
            const kid = try mupdf.arrayGet(ed.fz, kids, i);
            const on = try ed.call(.pdf_button_field_on_state, .{kid});
            if (std.mem.eql(u8, try mupdf.toName(ed.fz, on), value)) break;
        } else return value;
    }
}

/// Sets a button widget's on-state name in `/AP/N` so MuPDF recognizes it on resynthesis.
fn setOnState(ed: Edit, annot: *Annot, value: [:0]const u8, chosen: bool) Error!void {
    const obj = mc.pdf_annot_obj(ed.fz, annot);
    const on = (try ed.call(.pdf_new_name, .{value.ptr})).?;
    defer mc.pdf_drop_obj(ed.fz, on);
    const ap = (try ed.call(.pdf_dict_put_dict, .{ obj, name("AP"), @as(c_int, 1) })).?;
    const normal = (try ed.call(.pdf_dict_put_dict, .{ ap, name("N"), @as(c_int, 2) })).?;
    _ = try ed.call(.pdf_dict_put_dict, .{ normal, on, @as(c_int, 0) });
    try ed.call(.pdf_dict_put, .{ obj, name("AS"), if (chosen) on else name("Off") });
    mc.pdf_annot_request_resynthesis(ed.fz, annot);
}

/// Updates a form field's name, tooltip, flags, radio on-state, and optional choice options.
/// Returns true if the field has sibling widgets on other pages.
pub fn setFieldProps(ed: Edit, page_index: usize, obj_num: i32, props: Document.FieldProps, options: ?[]const Document.ChoiceOption) Error!bool {
    const page = try ed.loadPage(ed.pdf, page_index);
    defer ed.dropPage(page);
    const annot = try ed.findAnnot(page, obj_num);
    if (try ed.annotType(annot) != mc.PDF_ANNOT_WIDGET) return ed.fail("Not a form field");
    const obj = mc.pdf_annot_obj(ed.fz, annot);
    const field = try mupdf.fieldOf(ed.fz, obj.?);
    if (props.name.len == 0) return ed.fail("A field needs a name");
    try ed.call(.pdf_dict_put_text_string, .{ field, name("T"), props.name.ptr });
    if (props.tooltip.len > 0) {
        try ed.call(.pdf_dict_put_text_string, .{ field, name("TU"), props.tooltip.ptr });
    } else {
        try ed.call(.pdf_dict_del, .{ field, name("TU") });
    }
    const widget_type = try ed.call(.pdf_widget_type, .{annot});
    var ff: i64 = try ed.call(.pdf_field_flags, .{obj});
    ff &= ~(ff_read_only | ff_required | ff_multiline);
    if (props.read_only) ff |= ff_read_only;
    if (props.required) ff |= ff_required;
    if (props.multiline and widget_type == mc.PDF_WIDGET_TYPE_TEXT) ff |= ff_multiline;
    try ed.call(.pdf_dict_put_int, .{ field, name("Ff"), ff });
    if (widget_type == mc.PDF_WIDGET_TYPE_RADIOBUTTON and props.value.len > 0) try setRadioValue(ed, annot, field, props.value);
    if (options) |opts| try setChoiceOptions(ed, field, widget_type, opts);
    try mupdf.markFieldDirty(ed.fz, field, 0);
    mc.pdf_annot_request_resynthesis(ed.fz, annot);
    _ = try ed.call(.pdf_update_open_pages, .{ed.pdf});
    return redrawShared(ed, field);
}

fn setRadioValue(ed: Edit, annot: *Annot, field: *Obj, value: [:0]const u8) Error!void {
    if (std.mem.eql(u8, value, "Off")) return ed.fail("A radio button's value can't be Off");
    const obj = mc.pdf_annot_obj(ed.fz, annot);
    const old = try ed.call(.pdf_button_field_on_state, .{obj});
    if (std.mem.eql(u8, try mupdf.toName(ed.fz, old), value)) return;
    const as = try mupdf.get(ed.fz, obj, "AS");
    const chosen = as != null and !try mupdf.isName(ed.fz, as, "Off");
    try setOnState(ed, annot, value, chosen);
    if (chosen) try ed.call(.pdf_dict_put, .{ field, name("V"), try mupdf.get(ed.fz, obj, "AS") });
}

/// Fills form fields from `entries` by full field name.
pub fn fillForm(ed: Edit, entries: []const FormData.Entry) mupdf.Error!FormData.Filled {
    return FormData.fill(ed.fz, ed.pdf, entries);
}

fn setChoiceOptions(ed: Edit, field: *Obj, widget_type: c_uint, options: []const Document.ChoiceOption) Error!void {
    if (widget_type != mc.PDF_WIDGET_TYPE_COMBOBOX and widget_type != mc.PDF_WIDGET_TYPE_LISTBOX) return ed.fail("Not a choice field");
    const opt = (try ed.call(.pdf_dict_put_array, .{ field, name("Opt"), @as(c_int, @intCast(options.len)) })).?;
    for (options) |o| {
        if (std.mem.eql(u8, o.value, o.label)) {
            try ed.call(.pdf_array_push_text_string, .{ opt, o.label.ptr });
            continue;
        }
        const pair = (try ed.call(.pdf_new_array, .{ ed.pdf, @as(c_int, 2) })).?;
        defer mc.pdf_drop_obj(ed.fz, pair);
        try ed.call(.pdf_array_push_text_string, .{ pair, o.value.ptr });
        try ed.call(.pdf_array_push_text_string, .{ pair, o.label.ptr });
        try ed.call(.pdf_array_push, .{ opt, pair });
    }
    const value = std.mem.span(try ed.call(.pdf_dict_get_text_string, .{ field, name("V") }));
    for (options) |o| {
        if (std.mem.eql(u8, o.value, value)) break;
    } else try ed.call(.pdf_dict_del, .{ field, name("V") });
}
