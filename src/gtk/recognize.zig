//! Recognize Text dialog: Tesseract reads scanned pages, in the language chosen, and
//! their text is laid unseen over them, to search, select and copy

const std = @import("std");
const c = @import("c");
const core = @import("core");
const ocr = core.ocr;
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const rows = @import("rows.zig");
const tools = @import("tools.zig");
const settings = @import("settings.zig");
const PagePicker = @import("PagePicker.zig");

pub const Options = struct {
    pages: PagePicker.Choice = .{ .which = .all },
    /// Tesseract's name for it; one of `languages`
    language: [:0]const u8 = "",
    skip_text: bool = true,
};

var last: Options = .{};

/// Found by `probe`, for the app's life
var data_dir: ?[:0]const u8 = null;
var languages: []const [:0]const u8 = &.{};

/// Whether this build reads text, and where Tesseract's languages are; once, at startup
pub fn probe(io: std.Io) void {
    const ctx = core.mupdf.Ctx.init(io, 0) orelse return;
    defer ctx.deinit();
    if (!ocr.available(ctx)) return;
    const dir = ocr.dataDir(io) orelse return;
    const found = ocr.languages(std.heap.c_allocator, io, dir) catch return;
    if (found.len == 0) return std.heap.c_allocator.free(found);
    data_dir = dir;
    languages = found;
}

/// Text can be read: MuPDF has Tesseract and a language is installed
pub fn available() bool {
    return languages.len > 0;
}

pub fn dataDir() [:0]const u8 {
    return data_dir.?;
}

/// Tesseract's languages, with the locale's own code for picking the user's
const Language = struct { code: []const u8, locale: []const u8, name: [*:0]const u8 };
const known = [_]Language{
    .{ .code = "ara", .locale = "ar", .name = i18n.mark("Arabic") },
    .{ .code = "ben", .locale = "bn", .name = i18n.mark("Bengali") },
    .{ .code = "bul", .locale = "bg", .name = i18n.mark("Bulgarian") },
    .{ .code = "cat", .locale = "ca", .name = i18n.mark("Catalan") },
    .{ .code = "ces", .locale = "cs", .name = i18n.mark("Czech") },
    .{ .code = "chi_sim", .locale = "zh", .name = i18n.mark("Chinese (Simplified)") },
    .{ .code = "chi_tra", .locale = "zh_TW", .name = i18n.mark("Chinese (Traditional)") },
    .{ .code = "dan", .locale = "da", .name = i18n.mark("Danish") },
    .{ .code = "deu", .locale = "de", .name = i18n.mark("German") },
    .{ .code = "ell", .locale = "el", .name = i18n.mark("Greek") },
    .{ .code = "eng", .locale = "en", .name = i18n.mark("English") },
    .{ .code = "est", .locale = "et", .name = i18n.mark("Estonian") },
    .{ .code = "eus", .locale = "eu", .name = i18n.mark("Basque") },
    .{ .code = "fas", .locale = "fa", .name = i18n.mark("Persian") },
    .{ .code = "fin", .locale = "fi", .name = i18n.mark("Finnish") },
    .{ .code = "fra", .locale = "fr", .name = i18n.mark("French") },
    .{ .code = "glg", .locale = "gl", .name = i18n.mark("Galician") },
    .{ .code = "heb", .locale = "he", .name = i18n.mark("Hebrew") },
    .{ .code = "hin", .locale = "hi", .name = i18n.mark("Hindi") },
    .{ .code = "hrv", .locale = "hr", .name = i18n.mark("Croatian") },
    .{ .code = "hun", .locale = "hu", .name = i18n.mark("Hungarian") },
    .{ .code = "ind", .locale = "id", .name = i18n.mark("Indonesian") },
    .{ .code = "isl", .locale = "is", .name = i18n.mark("Icelandic") },
    .{ .code = "ita", .locale = "it", .name = i18n.mark("Italian") },
    .{ .code = "jpn", .locale = "ja", .name = i18n.mark("Japanese") },
    .{ .code = "kor", .locale = "ko", .name = i18n.mark("Korean") },
    .{ .code = "lat", .locale = "la", .name = i18n.mark("Latin") },
    .{ .code = "lav", .locale = "lv", .name = i18n.mark("Latvian") },
    .{ .code = "lit", .locale = "lt", .name = i18n.mark("Lithuanian") },
    .{ .code = "nld", .locale = "nl", .name = i18n.mark("Dutch") },
    .{ .code = "nor", .locale = "nb", .name = i18n.mark("Norwegian") },
    .{ .code = "pol", .locale = "pl", .name = i18n.mark("Polish") },
    .{ .code = "por", .locale = "pt", .name = i18n.mark("Portuguese") },
    .{ .code = "ron", .locale = "ro", .name = i18n.mark("Romanian") },
    .{ .code = "rus", .locale = "ru", .name = i18n.mark("Russian") },
    .{ .code = "slk", .locale = "sk", .name = i18n.mark("Slovak") },
    .{ .code = "slv", .locale = "sl", .name = i18n.mark("Slovenian") },
    .{ .code = "spa", .locale = "es", .name = i18n.mark("Spanish") },
    .{ .code = "srp", .locale = "sr", .name = i18n.mark("Serbian") },
    .{ .code = "swe", .locale = "sv", .name = i18n.mark("Swedish") },
    .{ .code = "tha", .locale = "th", .name = i18n.mark("Thai") },
    .{ .code = "tur", .locale = "tr", .name = i18n.mark("Turkish") },
    .{ .code = "ukr", .locale = "uk", .name = i18n.mark("Ukrainian") },
    .{ .code = "vie", .locale = "vi", .name = i18n.mark("Vietnamese") },
};

/// Its name, else Tesseract's code for it
fn nameOf(code: [:0]const u8) [*:0]const u8 {
    for (known) |l| if (std.mem.eql(u8, l.code, code)) return tr(l.name);
    return code.ptr;
}

fn languageIndex(code: []const u8) ?usize {
    for (languages, 0..) |l, i| if (std.mem.eql(u8, l, code)) return i;
    return null;
}

/// What Recognize Text reads in, unasked: the one chosen last, else the user's
pub fn defaultLanguageCode() [:0]const u8 {
    return languages[defaultLanguage()];
}

/// The one chosen last, else the user's, else English, else the first
fn defaultLanguage() usize {
    if (languageIndex(settings.ocrLanguage())) |i| return i;
    const names = c.g_get_language_names();
    var n: usize = 0;
    while (names[n]) |locale| : (n += 1) {
        for (known) |l| if (std.mem.eql(u8, l.locale, std.mem.span(locale))) {
            if (languageIndex(l.code)) |i| return i;
        };
    }
    return languageIndex("eng") orelse 0;
}

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    language: *c.AdwComboRow,
    pages: PagePicker,
    skip_text: *c.AdwSwitchRow,
};

/// Recognize closes it and calls `onChosen`; only while `available`. For files, with no
/// `page_count`, all their pages are read
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    page_count: ?usize,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const labels = allocator.allocSentinel(?[*:0]const u8, languages.len, null) catch return;
    defer allocator.free(labels);
    for (labels, languages) |*label, code| label.* = nameOf(code);
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create(tr("Recognize Text"), tr("_Recognize"), false);

    const g = d.group("", tr("Scanned pages get text to search, select and copy, laid over them unseen"));
    const language = rows.comboRow(g, tr("Language"), labels.ptr, defaultLanguage());

    const pg = d.group("", null);
    const pages = PagePicker.add(pg, last.pages, page_count orelse 0);
    // Its own group for files, as the pages' is hidden
    const sg = if (page_count == null) d.group("", null) else pg;
    const skip_text = rows.switchRow(sg, tr("Skip Pages with Text"), tr("Leave pages that can be searched already"), last.skip_text);

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .language = language,
        .pages = pages,
        .skip_text = skip_text,
    };
    pages.connect(&onChanged, state);
    ui.connect(d.ok, "clicked", &onRecognize, state);
    update(state);
    d.present(parent, State, state);
}

fn update(state: *State) void {
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(state.pages.update(state.allocator)));
}

fn onChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onRecognize(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const language = languages[@min(c.adw_combo_row_get_selected(state.language), languages.len - 1)];
    settings.setOcrLanguage(language);
    last = .{
        .pages = state.pages.choice(),
        .language = language,
        .skip_text = rows.isOn(state.skip_text),
    };
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(last);
}
