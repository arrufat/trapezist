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
var app_io: std.Io = undefined;
var engine_available: bool = false;
var cache_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
var cache_dir: ?[:0]const u8 = null;

/// Whether this build reads text, and where downloaded languages are stored; once, at startup
pub fn probe(io: std.Io) void {
    app_io = io;
    cache_dir = std.fmt.bufPrintSentinel(&cache_dir_buf, "{s}/trapezist/tessdata", .{std.mem.span(c.g_get_user_cache_dir())}, 0) catch null;
    const ctx = core.mupdf.Ctx.init(io, 0) orelse return;
    defer ctx.deinit();
    engine_available = ocr.available(ctx);
}

/// Text can be read: MuPDF has Tesseract built in (languages can be downloaded on demand)
pub fn available() bool {
    return engine_available;
}

/// Writable directory where downloaded `.traineddata` files are stored
pub fn cacheDir() ?[:0]const u8 {
    return cache_dir;
}

/// Directory holding `code.traineddata` (prefers $TESSDATA_PREFIX and system dirs over cache)
pub fn dataDirFor(code: []const u8) ?[:0]const u8 {
    return ocr.findLanguageDir(app_io, code, cache_dir);
}

pub fn isInstalled(code: []const u8) bool {
    return dataDirFor(code) != null;
}

/// Tesseract's languages, with the locale's own code for picking the user's
const Language = struct { code: [:0]const u8, locale: []const u8, name: [*:0]const u8 };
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
pub fn nameOf(code: [:0]const u8) [*:0]const u8 {
    for (known) |l| if (std.mem.eql(u8, l.code, code)) return tr(l.name);
    return code.ptr;
}

fn languageIndex(code: []const u8) ?usize {
    for (known, 0..) |l, i| if (std.mem.eql(u8, l.code, code)) return i;
    return null;
}

/// What Recognize Text reads in, unasked: the one chosen last, else the user's
pub fn defaultLanguageCode() [:0]const u8 {
    return known[defaultLanguage()].code;
}

/// The one chosen last, else the user's installed, else any installed, else the user's, else English
fn defaultLanguage() usize {
    if (languageIndex(settings.ocrLanguage())) |i| return i;
    const names = c.g_get_language_names();
    var user_match: ?usize = null;
    var n: usize = 0;
    while (names[n]) |locale| : (n += 1) {
        for (known) |l| if (std.mem.eql(u8, l.locale, std.mem.span(locale))) {
            const idx = languageIndex(l.code).?;
            if (isInstalled(l.code)) return idx;
            if (user_match == null) user_match = idx;
        };
    }
    if (user_match) |i| return i;
    for (known, 0..) |l, i| if (isInstalled(l.code)) return i;
    return languageIndex("eng") orelse 0;
}

const Download = struct {
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    canceled: std.atomic.Value(bool) = .init(false),
    orphaned: std.atomic.Value(bool) = .init(false),
    progress: ocr.Progress = .{},
    code: [:0]const u8,
    dest: [:0]const u8,

    fn run(self: *Download) void {
        ocr.downloadLanguageWithProgress(std.heap.c_allocator, app_io, self.code, self.dest, &self.progress) catch |err| {
            std.log.warn("Couldn't download OCR language {s}: {s}", .{ self.code, @errorName(err) });
            self.failed.store(true, .release);
        };
        if (self.orphaned.swap(true, .acq_rel)) {
            std.heap.c_allocator.destroy(self);
            return;
        }
        self.done.store(true, .release);
    }
};

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    language: *c.AdwComboRow,
    pages: PagePicker,
    skip_text: *c.AdwSwitchRow,
    status: *c.GtkLabel,
    progress_bar: *c.GtkProgressBar,
    installed: [known.len]bool = undefined,
    downloading: bool = false,
    alive: bool = true,
    poll_id: c.guint = 0,
    download: ?*Download = null,
    selected_code: [:0]const u8 = "",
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
    const state = allocator.create(State) catch return;
    var installed: [known.len]bool = undefined;
    var label_bufs: [known.len]?[*:0]u8 = @splat(null);
    defer for (label_bufs) |b| if (b) |ptr| c.g_free(ptr);
    var labels: [known.len:null]?[*:0]const u8 = @splat(null);
    for (known, 0..) |l, i| {
        installed[i] = isInstalled(l.code);
        if (installed[i]) {
            labels[i] = tr(l.name);
        } else {
            const formatted = c.g_strdup_printf("%s (%s)", tr(l.name), tr("download"));
            label_bufs[i] = formatted;
            labels[i] = formatted;
        }
    }

    const d = tools.Dialog.create(tr("Recognize Text"), tr("_Recognize"), false);

    const g = d.group("", tr("Scanned pages get text to search, select and copy, laid over them unseen"));
    const language = rows.comboRow(g, tr("Language"), &labels, defaultLanguage());

    const pg = d.group("", null);
    const pages = PagePicker.add(pg, last.pages, page_count orelse 0);
    // Its own group for files, as the pages' is hidden
    const sg = if (page_count == null) d.group("", null) else pg;
    const skip_text = rows.switchRow(sg, tr("Skip Pages with Text"), tr("Leave pages that can be searched already"), last.skip_text);

    const status = ui.cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, status), "dim-label");
    c.gtk_widget_set_halign(ui.cast(*c.GtkWidget, status), c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_top(ui.cast(*c.GtkWidget, status), 4);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, status), 0);
    c.adw_preferences_group_add(sg, ui.cast(*c.GtkWidget, status));

    const progress_bar = ui.cast(*c.GtkProgressBar, c.gtk_progress_bar_new());
    c.gtk_widget_set_margin_top(ui.cast(*c.GtkWidget, progress_bar), 4);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, progress_bar), 0);
    c.adw_preferences_group_add(sg, ui.cast(*c.GtkWidget, progress_bar));

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .language = language,
        .pages = pages,
        .skip_text = skip_text,
        .status = status,
        .progress_bar = progress_bar,
        .installed = installed,
    };
    pages.connect(&onChanged, state);
    ui.connect(language, "notify::selected", &onChanged, state);
    ui.connect(d.ok, "clicked", &onRecognize, state);
    ui.connect(d.dialog, "closed", &onClosed, state);
    update(state);
    d.present(parent, State, state);
}

fn update(state: *State) void {
    const idx = @min(c.adw_combo_row_get_selected(state.language), known.len - 1);
    const is_inst = state.installed[idx];
    c.gtk_button_set_label(ui.cast(*c.GtkButton, state.dialog.ok), if (is_inst) tr("_Recognize") else tr("_Download & Recognize"));
    const pages_ok = state.pages.update(state.allocator);
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(!state.downloading and pages_ok and (is_inst or cache_dir != null)));
    c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, state.language), @intFromBool(!state.downloading));
}

fn onChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onClosed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    state.alive = false;
    if (state.poll_id != 0) {
        _ = c.g_source_remove(state.poll_id);
        state.poll_id = 0;
    }
    if (state.download) |dl| {
        state.download = null;
        dl.canceled.store(true, .release);
        if (dl.orphaned.swap(true, .acq_rel)) {
            std.heap.c_allocator.destroy(dl);
        }
    }
}

fn finish(state: *State, code: [:0]const u8) void {
    settings.setOcrLanguage(code);
    last = .{
        .pages = state.pages.choice(),
        .language = code,
        .skip_text = rows.isOn(state.skip_text),
    };
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(last);
}

fn onRecognize(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (state.downloading) return;
    const idx = @min(c.adw_combo_row_get_selected(state.language), known.len - 1);
    const code = known[idx].code;
    if (state.installed[idx] or isInstalled(code)) {
        state.installed[idx] = true;
        return finish(state, code);
    }
    const dest = cache_dir orelse return;
    const dl = std.heap.c_allocator.create(Download) catch return;
    dl.* = .{ .code = code, .dest = dest };
    const thread = std.Thread.spawn(.{}, Download.run, .{dl}) catch {
        std.heap.c_allocator.destroy(dl);
        return;
    };
    thread.detach();
    state.downloading = true;
    state.selected_code = code;
    state.download = dl;
    const msg = c.g_strdup_printf(tr("Downloading %s…"), tr(known[idx].name));
    defer c.g_free(msg);
    c.gtk_label_set_text(state.status, msg);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.status), 1);
    c.gtk_progress_bar_set_fraction(state.progress_bar, 0);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.progress_bar), 1);
    update(state);
    state.poll_id = c.g_timeout_add(100, &onDownloadPoll, state);
}

fn onDownloadPoll(data: ?*anyopaque) callconv(.c) c.gboolean {
    const state = ui.cast(*State, data.?);
    const dl = state.download orelse return c.G_SOURCE_REMOVE;
    if (!dl.done.load(.acquire)) {
        const received = dl.progress.received.load(.acquire);
        const total = dl.progress.total.load(.acquire);
        if (total > 0) {
            const frac = @min(1.0, @as(f64, @floatFromInt(received)) / @as(f64, @floatFromInt(total)));
            c.gtk_progress_bar_set_fraction(state.progress_bar, frac);
            const rec_s = c.g_format_size(received);
            defer c.g_free(rec_s);
            const tot_s = c.g_format_size(total);
            defer c.g_free(tot_s);
            const msg = c.g_strdup_printf(tr("Downloading %s… (%s / %s)"), nameOf(dl.code), rec_s, tot_s);
            defer c.g_free(msg);
            c.gtk_label_set_text(state.status, msg);
        } else {
            c.gtk_progress_bar_pulse(state.progress_bar);
        }
        return 1;
    }

    const failed = dl.failed.load(.acquire);
    const canceled = dl.canceled.load(.acquire);
    const code = dl.code;
    std.heap.c_allocator.destroy(dl);
    state.download = null;
    state.poll_id = 0;

    if (canceled or !state.alive) return c.G_SOURCE_REMOVE;
    state.downloading = false;
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.progress_bar), 0);
    if (failed or !isInstalled(code)) {
        c.gtk_label_set_text(state.status, tr("Could not download language data. Check your connection and try again."));
        c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.status), 1);
        update(state);
        return c.G_SOURCE_REMOVE;
    }
    if (languageIndex(code)) |i| state.installed[i] = true;
    finish(state, code);
    return c.G_SOURCE_REMOVE;
}
