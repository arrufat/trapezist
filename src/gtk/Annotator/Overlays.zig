//! Inline text editing and on-page form field overlay coordination for `Annotator`.
const std = @import("std");
const c = @import("c");
const core = @import("core");
const Document = core.Document;
const PageAnnot = Document.PageAnnot;
const AnnotRef = Document.AnnotRef;
const dark = core.dark;
const signing = core.signing;
const Annotator = @import("../Annotator.zig");
const Window = @import("../Window.zig");
const Bar = @import("Bar.zig");
const InlineText = @import("InlineText.zig");
const FieldEditor = @import("FieldEditor.zig");
const SignWithCertificate = @import("../signatures/SignWithCertificate.zig");
const Canvas = @import("../Canvas.zig");
const dialogs = @import("../dialogs.zig");
const draw = @import("../draw.zig");
const fonts = @import("../fonts.zig");
const ui = @import("../ui.zig");
const cast = ui.cast;
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

/// Follow-up action after confirming whole-font embedding on commit.
pub const AfterWholeFont = union(enum) {
    finish,
    tool: Bar.Tool,
    save,
    save_as,
};

pub fn restyleInlineText(self: *Annotator, font: Document.FreeTextFont, font_size: f32, color: [3]f32) void {
    var display = color;
    if (self.window().dark_mode) display = dark.color(color);
    self.inline_text.setStyle(font, font_size, color, display);
    self.updateUndoRedoState();
    if (self.inline_text.target.obj_num == 0) {
        self.freetext_font = font;
        self.freetext_font_size = font_size;
        self.colors.set(.freetext, color);
    }
}

pub fn beginInlineText(self: *Annotator, target: InlineText.Target, initial_text: []const u8, runs: []const InlineText.Run) void {
    const w = self.window();
    // Copy before `finishInlineText`, which may invalidate the annotation cache.
    const text = w.allocator.dupe(u8, initial_text) catch return;
    defer w.allocator.free(text);
    finishInlineText(self);
    self.selected = null;
    const doc = w.doc orelse return;
    if (target.obj_num != 0) {
        doc.setHiddenAnnot(.{ .page_index = target.page_index, .obj_num = target.obj_num });
    }
    finishField(self);
    var rgb = target.color;
    if (w.dark_mode) rgb = dark.color(target.color);
    self.inline_text.begin(w.canvas, target, text, runs, rgb, w.dark_mode, &onPlaceInlineText, &onInlineTextDone, &onInlineTextLook, self);
    if (self.inline_text.isRich()) {
        self.inline_text.doc_families = self.doc_families.list;
        fonts.readInstalledFamilies(w.io, onInstalledFamilies);
        w.annot_bar.setFamilies(self.doc_families.list, fonts.installed);
    }
    self.syncBar();
    self.updateUndoRedoState();
}

pub fn onInstalledFamilies() void {
    Window.forEachWindowCtx({}, struct {
        fn call(_: void, w: *Window, _: void) void {
            const self = &w.annotator;
            if (self.inline_text.isRich()) w.annot_bar.setFamilies(self.doc_families.list, fonts.installed);
        }
    }.call, {});
}

pub fn beginFreeTextEdit(self: *Annotator, page_index: usize, a: PageAnnot) void {
    beginInlineText(self, .{
        .page_index = page_index,
        .x_pt = a.rect.x0,
        .y_pt = a.rect.y0,
        .font = Annotator.fontOf(a),
        .font_size = a.font_size,
        .color = a.color,
        .obj_num = a.obj_num,
    }, if (a.contents) |s| s else "", &.{});
}

pub fn beginLineEdit(self: *Annotator, x: f64, y: f64) bool {
    const w = self.window();
    const doc = w.doc orelse return false;
    const hit = w.hitTestViewport(x, y) orelse return false;
    const line = doc.paragraphAt(w.allocator, hit.page_index, hit.x_pt, hit.y_pt) orelse return false;
    defer line.deinit(w.allocator);
    const size = std.math.clamp(@round(line.size * 2.0) / 2.0, Annotator.MIN_FONT_PT, Annotator.MAX_FONT_PT);
    if (!line.recognized) readDocFamilies(self, doc);
    const line_fonts = (if (line.recognized) null else doc.lineFonts(w.allocator, hit.page_index, line)) orelse &.{};
    defer Document.LineFont.deinitAll(line_fonts, w.allocator);
    var runs: std.ArrayList(InlineText.Run) = .empty;
    defer {
        for (runs.items) |r| w.allocator.free(r.families);
        runs.deinit(w.allocator);
    }
    for (line_fonts) |f| {
        const doc_family = fonts.docFamilyOf(self.doc_families.list, f.id);
        const families = (if (doc_family) |i| w.allocator.dupeSentinel(u8, self.doc_families.list[i].families, 0) catch null else runFamilies(doc, w, f)) orelse break;
        runs.append(w.allocator, .{
            .start = f.start,
            .families = families,
            .family_name = f.family_name,
            .doc_font = if (doc_family != null) f.id else 0,
            .family = f.family,
            .bold = f.bold,
            .italic = f.italic,
            .small_caps = f.small_caps,
            .scale = f.scale,
            .size = f.size,
            .color = f.color,
            .underline = f.underline,
            .strikethrough = f.strikethrough,
            .highlight = f.highlight,
        }) catch {
            w.allocator.free(families);
            break;
        };
    }
    beginInlineText(self, .{
        .page_index = hit.page_index,
        .x_pt = if (line.wrap) |wrap| wrap.left else line.origin.x,
        // Align editor's 0.8 em baseline with the line's baseline.
        .y_pt = line.origin.y - size * InlineText.BASELINE_EM,
        .font = line.family,
        .font_size = size,
        .color = line.color,
        .replaces = .{ .bbox = line.rect, .band = line.band(), .origin = line.origin, .size = line.size, .shown_size = size, .family = line.family, .color = line.color, .wrap = line.wrap, .recognized = line.recognized, .spacing = line.spacing() },
    }, line.text, runs.items);
    Canvas.queueDraw(w.canvas);
    return true;
}

fn readDocFamilies(self: *Annotator, doc: *Document) void {
    if (self.doc_families_of) |of| if (of.doc == doc and of.changes == doc.content_changes) return;
    const w = self.window();
    self.doc_families.deinit(w.allocator);
    self.doc_families = fonts.documentFamilies(w.allocator, w.io, doc);
    self.doc_families_of = .{ .doc = doc, .changes = doc.content_changes };
}

fn runFamilies(doc: *Document, w: *Window, f: Document.LineFont) ?[:0]u8 {
    var run = f;
    const file = if (f.id != 0) doc.documentFontFile(w.allocator, f.id) else null;
    defer if (file) |bytes| w.allocator.free(bytes);
    if (file) |bytes| run.file = bytes;
    return fonts.editorFamilies(w.allocator, w.io, run);
}

fn onInlineTextLook(userdata: ?*anyopaque) void {
    const self = cast(*Annotator, userdata orelse return);
    self.syncBar();
    self.updateUndoRedoState();
    self.window().syncSave();
}

pub fn drawReplacedLine(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32) void {
    if (!self.inline_text.isActive()) return;
    const t = self.inline_text.target;
    const r = t.replaces orelse return;
    if (t.page_index != page_index) return;
    const w = self.window();
    const paper: [3]f32 = if (w.dark_mode) dark.color(.{ 1.0, 1.0, 1.0 }) else .{ 1.0, 1.0, 1.0 };
    const s = w.layout.pageRectToScreen(page_index, rx, ry, .{
        .x0 = r.bbox.x0 - 1.0,
        .y0 = r.bbox.y0 - 1.0,
        .x1 = r.bbox.x1 + 1.0,
        .y1 = r.bbox.y1 + 1.0,
    }, 0.0);
    draw.rect(snapshot, s.x, s.y, s.w, s.h, draw.rgba3(paper, 1.0));
}

fn onPlaceInlineText(userdata: ?*anyopaque, _: *c.GtkWidget) void {
    const self: *Annotator = cast(*Annotator, userdata orelse return);
    const w = self.window();
    const t = self.inline_text.target;
    if (t.page_index >= w.layout.pageCount()) return self.inline_text.hide();
    const scroll = w.scrollPos();
    const page = w.layout.page_rects[t.page_index];
    const v = w.layout.pagePtToViewPt(t.page_index, t.x_pt, t.y_pt);
    const px_per_pt = w.layout.pxPerPt();
    self.inline_text.allocate(
        page.x - scroll.x + @as(f64, v.x) * px_per_pt,
        page.y - scroll.y + @as(f64, v.y) * px_per_pt,
        @as(f64, t.font_size) * px_per_pt,
        w.layout.rotation_deg,
    );
}

fn onInlineTextDone(userdata: ?*anyopaque) void {
    const self: *Annotator = cast(*Annotator, userdata orelse return);
    if (askWholeFont(self, .finish)) return;
    self.select(commitInlineText(self));
}

pub fn finishInlineText(self: *Annotator) void {
    if (commitInlineText(self)) |ref| self.keepAdded(ref);
}

fn commitInlineText(self: *Annotator) ?AnnotRef {
    const w = self.window();
    self.whole_font_then = null;
    const done = self.inline_text.finish(w.allocator) orelse return null;
    defer done.deinit(w.allocator);
    defer w.syncSave();
    defer self.updateUndoRedoState();
    defer self.syncBar();
    const t = done.target;
    if (t.replaces != null) {
        commitLineEdit(self, done);
        return null;
    }
    const doc = w.doc orelse return null;
    const editing = t.obj_num != 0;
    if (editing) doc.setHiddenAnnot(null);
    if (t.page_index >= w.layout.page_sizes_pt.len) return null;
    var ref: AnnotRef = .{ .page_index = t.page_index, .obj_num = t.obj_num };

    if (editing and !done.modified) return ref;
    if (done.isBlank()) {
        if (!editing) return null;
        doc.deleteAnnot(t.page_index, t.obj_num, false) catch {
            w.showDocError(tr("Couldn't delete the text"));
            w.invalidateAndRerenderPage(t.page_index);
            return ref;
        };
        return null;
    }

    const rect = done.annotRect();
    const result = if (editing)
        doc.updateFreeText(t.page_index, t.obj_num, rect, done.text, t.font, t.font_size, t.color, false)
    else if (doc.addFreeText(t.page_index, rect, done.text, t.font, t.font_size, t.color)) |obj_num| {
        ref.obj_num = obj_num;
    } else |e| e;
    _ = result catch {
        w.showDocError(tr("Couldn't save the text"));
        w.invalidateAndRerenderPage(t.page_index);
        return if (editing) ref else null;
    };
    return ref;
}

fn commitLineEdit(self: *Annotator, done: InlineText.Committed) void {
    const w = self.window();
    Canvas.queueDraw(w.canvas);
    if (!done.modified) return;
    const doc = w.doc orelse return;
    const fit = doc.replaceText(done.target.page_index, done.target.replaces.?.band, done.retype()) catch {
        w.showDocError(tr("Couldn't edit the text"));
        return;
    };
    if (fit == .overflows) w.showToast(tr("The text no longer fits on the page"));
}

/// Prompt before embedding a non-subsettable font whole; returns true if awaiting user confirmation.
pub fn askWholeFont(self: *Annotator, then: AfterWholeFont) bool {
    if (self.whole_font_then != null) return true;
    if (!self.inline_text.isActive() or self.inline_text.target.replaces == null) return false;
    const w = self.window();
    const doc = w.doc orelse return false;
    const done = self.inline_text.peek(w.allocator) orelse return false;
    defer done.deinit(w.allocator);
    if (!done.modified) return false;
    const font = (doc.retypeWholeFont(done.retype()) catch null) orelse return false;
    const size = c.g_format_size(font.bytes);
    defer c.g_free(size);
    var body_buf: [512]u8 = undefined;
    // Translators: %.*s is a font's family, %s a size such as "15.2 MB"
    const body = i18n.print(&body_buf, tr("“%.*s” can't be reduced to the letters used, so the whole font is added to the document, about %s."), .{ @as(c_int, @intCast(@min(font.family.len, 256))), font.family.ptr, size });
    self.whole_font_then = then;
    dialogs.confirm(cast(*c.GtkWidget, w.window), tr("Add Whole Font?"), body.ptr, tr("_Add Font"), Annotator, self, onAddWholeFont, onKeepEditing);
    return true;
}

fn onAddWholeFont(self: *Annotator) void {
    const then = self.whole_font_then orelse return;
    self.whole_font_then = null;
    if (!self.inline_text.isActive()) return;
    self.select(commitInlineText(self));
    const w = self.window();
    switch (then) {
        .finish => {},
        .tool => |tool| self.setTool(tool),
        .save => w.tab.session.save(),
        .save_as => w.tab.session.saveAs(),
    }
}

fn onKeepEditing(self: *Annotator) void {
    if (self.whole_font_then == null) return;
    self.whole_font_then = null;
    self.inline_text.grabFocus();
}

fn isFillable(a: PageAnnot) bool {
    if (a.annot_type != .widget or a.is_readonly) return false;
    return switch (a.widget_type) {
        .text, .choice, .checkbox, .radiobutton => true,
        else => false,
    };
}

fn isSignable(a: PageAnnot) bool {
    return signing.available and a.annot_type == .widget and a.widget_type == .signature and !a.is_readonly;
}

/// True if clicking `a` fills, toggles, or signs the form field.
pub fn isActionable(a: PageAnnot) bool {
    return isFillable(a) or isSignable(a);
}

pub fn fillField(self: *Annotator, hit: Annotator.AnnotHit) bool {
    if (hit.annot.is_readonly) return false;
    switch (hit.annot.widget_type) {
        .checkbox, .radiobutton => {
            const w = self.window();
            const doc = w.doc orelse return true;
            doc.toggleWidget(hit.page_index, hit.annot.obj_num) catch w.showDocError(tr("Couldn't change the field"));
        },
        .text => beginFieldEdit(self, hit.page_index, hit.annot),
        .choice => {
            beginFieldEdit(self, hit.page_index, hit.annot);
            self.field_editor.popup();
        },
        .signature => {
            if (!isSignable(hit.annot)) return false;
            SignWithCertificate.showField(self.window(), hit.page_index, hit.annot.obj_num);
        },
        else => return false,
    }
    return true;
}

fn beginFieldEdit(self: *Annotator, page_index: usize, field: PageAnnot) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const options: []Document.ChoiceOption = if (field.widget_type == .choice)
        doc.choiceOptions(w.allocator, page_index, field.obj_num) catch return w.showDocError(tr("Couldn't read the field"))
    else
        &.{};
    const text = w.allocator.dupe(u8, if (field.contents) |s| s else "") catch {
        if (field.widget_type == .choice) Document.freeChoiceOptions(w.allocator, options);
        return;
    };
    defer w.allocator.free(text);
    self.finishPending();
    self.selected = null;
    const kind: FieldEditor.Kind = switch (field.widget_type) {
        .text => .text,
        .choice => .choice,
        else => .toggle,
    };
    self.field_editor.begin(w.allocator, w.canvas, .{
        .page_index = page_index,
        .obj_num = field.obj_num,
        .kind = kind,
        .font_pt = field.font_size,
    }, text, options, w.dark_mode, &onPlaceField, &onFieldAction, self);
    Canvas.queueDraw(w.canvas);
}

fn onPlaceField(userdata: ?*anyopaque, _: *c.GtkWidget) void {
    const self: *Annotator = cast(*Annotator, userdata orelse return);
    const f = self.field_editor.field;
    const doc = self.window().doc orelse return self.field_editor.hide();
    const annot = doc.findAnnot(.{ .page_index = f.page_index, .obj_num = f.obj_num }) orelse return self.field_editor.hide();
    const r = self.window().screenRect(f.page_index, annot.rect, 0.0) orelse return self.field_editor.hide();
    const h_pt = annot.rect.y1 - annot.rect.y0;
    self.field_editor.allocate(r, if (h_pt > 0) r.h / h_pt else 1.0);
}

fn onFieldAction(userdata: ?*anyopaque, action: FieldEditor.Action) void {
    const self: *Annotator = cast(*Annotator, userdata orelse return);
    const w = self.window();
    const f = self.field_editor.field;
    switch (action) {
        .next, .previous => {
            finishField(self);
            const next = adjacentField(self, f.page_index, f.obj_num, action == .next) orelse return;
            revealField(self, next.page_index, next.annot);
            beginFieldEdit(self, next.page_index, next.annot);
        },
        .done => finishField(self),
        .cancel => self.field_editor.cancel(w.allocator, true),
        .toggle => {
            const doc = w.doc orelse return;
            doc.toggleWidget(f.page_index, f.obj_num) catch {
                return w.showDocError(tr("Couldn't change the field"));
            };
        },
    }
}

fn adjacentField(self: *Annotator, page_index: usize, obj_num: i32, forward: bool) ?struct { page_index: usize, annot: PageAnnot } {
    const doc = self.window().doc orelse return null;
    const count = doc.pageCount();
    if (count == 0) return null;
    var page = page_index;
    var start: ?usize = blk: {
        for (doc.getPageAnnots(page), 0..) |a, i| if (a.obj_num == obj_num) break :blk i;
        break :blk null;
    };
    for (0..count + 1) |_| {
        const annots = doc.getPageAnnots(page);
        if (forward) {
            const from = if (start) |i| i + 1 else 0;
            for (annots[@min(from, annots.len)..]) |a| if (isFillable(a)) return .{ .page_index = page, .annot = a };
            page = (page + 1) % count;
        } else {
            const to = start orelse annots.len;
            var i = @min(to, annots.len);
            while (i > 0) {
                i -= 1;
                if (isFillable(annots[i])) return .{ .page_index = page, .annot = annots[i] };
            }
            page = (page + count - 1) % count;
        }
        start = null;
    }
    return null;
}

fn revealField(self: *Annotator, page_index: usize, annot: PageAnnot) void {
    const w = self.window();
    if (w.screenRect(page_index, annot.rect, 0.0)) |r| {
        const vp = Canvas.getViewport(w.canvas);
        if (r.y >= 0 and r.y + r.h <= @as(f32, @floatFromInt(vp.h)) and r.x >= 0 and r.x + r.w <= @as(f32, @floatFromInt(vp.w))) return;
    }
    w.showPageAt(page_index, @max(0.0, annot.rect.y0 - 48.0));
}

pub fn isEditingField(self: *const Annotator, ref: AnnotRef) bool {
    if (!self.field_editor.isActive()) return false;
    const f = self.field_editor.field;
    return f.page_index == ref.page_index and f.obj_num == ref.obj_num;
}

pub fn onFieldEditor(self: *Annotator, x: f64, y: f64) bool {
    if (self.field_editor.contains(x, y)) return true;
    if (!self.field_editor.isActive()) return false;
    const hit = self.annotAtViewport(x, y, true) orelse return false;
    return isEditingField(self, hit.ref());
}

pub fn finishField(self: *Annotator) void {
    const w = self.window();
    const done = self.field_editor.finish(w.allocator) orelse return;
    defer w.allocator.free(done.text);
    if (!done.modified) return;
    const doc = w.doc orelse return;
    doc.setTextWidgetValue(done.field.page_index, done.field.obj_num, done.text) catch {
        return w.showDocError(tr("Couldn't change the field"));
    };
}
