//! Find and Redact dialog: scans pages for custom text/regex and validated PII presets,
//! presents checkable matches in a virtualized list, and marks checked hits in one undo step.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");
const core = @import("core");
const Document = core.Document;
const Search = core.Search;
const redact_patterns = core.redact_patterns;
const Preset = redact_patterns.Preset;
const PresetSet = redact_patterns.PresetSet;
const option_items = @import("Window/Search.zig").option_items;
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const rows = @import("rows.zig");
const tools = @import("tools.zig");
const PagePicker = @import("PagePicker.zig");
const cast = ui.cast;

const DEBOUNCE_MS: c.guint = 150;
const ITEM_KEY = "tpz-item";

pub const Initial = struct {
    query: [:0]const u8 = "",
    options: Search.Options = .{},
};

fn presetLabel(p: Preset) [*:0]const u8 {
    return switch (p) {
        .email => i18n.mark("Email Addresses"),
        .url => i18n.mark("URLs"),
        .iban => i18n.mark("IBANs"),
        .credit_card => i18n.mark("Credit Cards"),
        .ssn => i18n.mark("US Social Security Numbers"),
        .dni_nie => i18n.mark("Spanish DNI / NIE"),
        .ip_address => i18n.mark("IP Addresses"),
        .date => i18n.mark("Dates"),
        .phone => i18n.mark("Phone Numbers"),
    };
}

const presets_count = std.enums.values(Preset).len;

const Status = enum {
    ok,
    invalid_pattern,
    invalid_pages,
    empty_range,
};

var last_pages: PagePicker.Choice = .{};

const State = struct {
    allocator: Allocator,
    io: std.Io,
    doc: *Document,
    current_page: usize,
    dialog: tools.Dialog,
    on_mark: tools.Callback([]const Document.RedactionTarget),

    entry: *c.AdwEntryRow,
    opt_checks: [option_items.len]*c.GtkCheckButton,
    presets_expander: *c.AdwExpanderRow,
    preset_checks: [presets_count]*c.GtkCheckButton,
    picker: PagePicker,
    matches_group: *c.AdwPreferencesGroup,
    toggle_all_btn: *c.GtkButton,
    results_model: *c.GtkStringList,

    scan: redact_patterns.Scan,
    checked_count: usize = 0,
    status: Status = .ok,
    debounce: c.guint = 0,
    idle: c.guint = 0,

    pub fn deinit(self: *State) void {
        self.stopTimers();
        self.scan.deinit();
    }

    fn stopTimers(self: *State) void {
        ui.removeSource(&self.debounce);
        ui.removeSource(&self.idle);
    }

    fn options(self: *const State) Search.Options {
        var opts: Search.Options = .{};
        inline for (option_items, 0..) |spec, i| {
            @field(opts, spec.field) = c.gtk_check_button_get_active(self.opt_checks[i]) != 0;
        }
        return opts;
    }

    fn selectedPresets(self: *const State) PresetSet {
        var set: PresetSet = .empty;
        for (std.enums.values(Preset), self.preset_checks) |p, btn| {
            if (c.gtk_check_button_get_active(btn) != 0) set.insert(p);
        }
        return set;
    }
};

/// Present the Find and Redact dialog for `doc`. `onMark` receives a temporary slice of
/// checked targets valid only for the duration of the callback.
pub fn show(
    allocator: Allocator,
    io: std.Io,
    parent: *c.GtkWidget,
    doc: *Document,
    current_page: usize,
    initial: Initial,
    comptime T: type,
    target: *T,
    comptime onMark: fn (*T, []const Document.RedactionTarget) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create(tr("Find and Redact"), tr("_Mark for Redaction"), false);
    d.setWidth(560);

    const query_group = d.group(tr("Text or Pattern"), tr("Find text, regular expressions, or personal information to mark for redaction"));
    const entry = rows.entryRow(query_group, tr("Text to find…"), initial.query);
    const opts_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12);
    c.gtk_widget_set_margin_start(opts_box, 12);
    c.gtk_widget_set_margin_end(opts_box, 12);
    c.gtk_widget_set_margin_top(opts_box, 6);
    c.gtk_widget_set_margin_bottom(opts_box, 6);
    var opt_checks: [option_items.len]*c.GtkCheckButton = undefined;
    var lbl_buf: [128]u8 = undefined;
    inline for (option_items, 0..) |spec, i| {
        const chk = cast(*c.GtkCheckButton, c.gtk_check_button_new_with_label(stripMnemonic(&lbl_buf, tr(spec.label)).ptr));
        c.gtk_check_button_set_active(chk, @intFromBool(@field(initial.options, spec.field)));
        c.gtk_box_append(cast(*c.GtkBox, opts_box), cast(*c.GtkWidget, chk));
        opt_checks[i] = chk;
    }
    c.adw_preferences_group_add(query_group, plainListRow(opts_box));

    const presets_group = d.group(null, null);
    const presets_expander = cast(*c.AdwExpanderRow, c.adw_expander_row_new());
    c.adw_preferences_row_set_title(cast(*c.AdwPreferencesRow, presets_expander), tr("Personal Information Presets"));
    c.adw_expander_row_set_expanded(presets_expander, @intFromBool(initial.query.len == 0));
    c.adw_preferences_group_add(presets_group, cast(*c.GtkWidget, presets_expander));

    const grid = cast(*c.GtkGrid, c.gtk_grid_new());
    c.gtk_grid_set_column_spacing(grid, 18);
    c.gtk_grid_set_row_spacing(grid, 6);
    c.gtk_grid_set_column_homogeneous(grid, 1);
    const grid_w = cast(*c.GtkWidget, grid);
    ui.setMargins(grid_w, 12);
    var preset_checks: [presets_count]*c.GtkCheckButton = undefined;
    for (std.enums.values(Preset), 0..) |p, i| {
        const chk = cast(*c.GtkCheckButton, c.gtk_check_button_new_with_label(tr(presetLabel(p))));
        c.gtk_grid_attach(grid, cast(*c.GtkWidget, chk), @intCast(i % 2), @intCast(i / 2), 1, 1);
        preset_checks[i] = chk;
    }
    c.adw_expander_row_add_row(presets_expander, plainListRow(grid_w));

    const pages_group = d.group(tr("Pages"), null);
    const picker = PagePicker.add(pages_group, last_pages, doc.pageCount());

    const matches_group = d.group(tr("Matches"), tr("Enter text or select a preset to search"));
    const toggle_all_btn = cast(*c.GtkButton, c.gtk_button_new_with_label(tr("Clear All")));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, toggle_all_btn), "flat");
    c.gtk_widget_set_valign(cast(*c.GtkWidget, toggle_all_btn), c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, toggle_all_btn), 0);
    c.adw_preferences_group_set_header_suffix(matches_group, cast(*c.GtkWidget, toggle_all_btn));

    const results_model = c.gtk_string_list_new(null).?;
    const selection = c.gtk_no_selection_new(cast(*c.GListModel, results_model)).?;
    const factory = c.gtk_signal_list_item_factory_new().?;
    const results_view = c.gtk_list_view_new(cast(*c.GtkSelectionModel, selection), factory);
    c.gtk_widget_add_css_class(results_view, "boxed-list");
    const scrolled = ui.scrolledFor(results_view, .{
        .propagate_natural_height = true,
        .max_content_height = 280,
    });
    c.adw_preferences_group_add(matches_group, cast(*c.GtkWidget, scrolled));

    state.* = .{
        .allocator = allocator,
        .io = io,
        .doc = doc,
        .current_page = current_page,
        .dialog = d,
        .on_mark = .init(T, target, onMark),
        .entry = entry,
        .opt_checks = opt_checks,
        .presets_expander = presets_expander,
        .preset_checks = preset_checks,
        .picker = picker,
        .matches_group = matches_group,
        .toggle_all_btn = toggle_all_btn,
        .results_model = results_model,
        .scan = .init(allocator),
    };

    ui.connect(factory, "setup", &onRowSetup, state);
    ui.connect(factory, "bind", &onRowBind, state);
    ui.connect(d.dialog, "closed", &onDialogClosed, state);
    for (opt_checks) |chk| ui.connect(chk, "toggled", &onCheckToggled, state);
    for (preset_checks) |chk| ui.connect(chk, "toggled", &onCheckToggled, state);
    rows.onChange(.{ entry, picker.range_row }, State, state, scheduleScan);
    rows.onChange(.{picker.which_row}, State, state, startScan);
    ui.connect(toggle_all_btn, "clicked", &onToggleAll, state);
    ui.connect(d.ok, "clicked", &onMarkClicked, state);

    _ = state.picker.update(state.allocator);
    syncControls(state);
    if (initial.query.len > 0) startScan(state);
    d.present(parent, State, state);
}

fn stripMnemonic(buf: []u8, raw: [*:0]const u8) [:0]const u8 {
    var src: []const u8 = std.mem.span(raw);
    if (src.len >= 4 and src[src.len - 4] == '(' and src[src.len - 3] == '_' and std.ascii.isAlphanumeric(src[src.len - 2]) and src[src.len - 1] == ')') {
        src = src[0 .. src.len - 4];
    }
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len and n + 1 < buf.len) : (i += 1) {
        if (src[i] == '_') {
            if (i + 1 < src.len and src[i + 1] == '_') {
                buf[n] = '_';
                n += 1;
                i += 1;
            }
            continue;
        }
        buf[n] = src[i];
        n += 1;
    }
    buf[n] = 0;
    return buf[0..n :0];
}

fn plainListRow(child: *c.GtkWidget) *c.GtkWidget {
    const row = c.gtk_list_box_row_new();
    c.gtk_list_box_row_set_activatable(cast(*c.GtkListBoxRow, row), 0);
    c.gtk_list_box_row_set_child(cast(*c.GtkListBoxRow, row), child);
    return row;
}

fn syncPresetsSubtitle(self: *State) void {
    const n = self.scan.presets.count();
    if (n == 0) {
        c.adw_expander_row_set_subtitle(self.presets_expander, tr("None selected"));
        return;
    }
    var buf: [64]u8 = undefined;
    c.adw_expander_row_set_subtitle(self.presets_expander, i18n.print(&buf, tr("%d selected"), .{@as(c_int, @intCast(n))}).ptr);
}

fn syncControls(self: *State) void {
    syncPresetsSubtitle(self);
    const total = self.scan.hits.items.len;
    const checked = self.checked_count;
    const scanning = self.idle != 0;

    var ok_buf: [64]u8 = undefined;
    if (checked == 0) {
        c.gtk_button_set_label(cast(*c.GtkButton, self.dialog.ok), tr("_Mark for Redaction"));
        c.gtk_widget_set_sensitive(self.dialog.ok, 0);
    } else {
        const fmt = i18n.trn("_Mark %d Match for Redaction", "_Mark %d Matches for Redaction", checked);
        c.gtk_button_set_label(cast(*c.GtkButton, self.dialog.ok), i18n.print(&ok_buf, fmt, .{@as(c_int, @intCast(checked))}).ptr);
        c.gtk_widget_set_sensitive(self.dialog.ok, 1);
    }

    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.toggle_all_btn), @intFromBool(total > 0));
    if (total > 0) {
        c.gtk_button_set_label(self.toggle_all_btn, if (checked == total) tr("Clear All") else tr("Select All"));
    }

    const entry_w = cast(*c.GtkWidget, self.entry);
    if (self.status == .invalid_pattern) c.gtk_widget_add_css_class(entry_w, "error") else c.gtk_widget_remove_css_class(entry_w, "error");

    var desc_buf: [128]u8 = undefined;
    const desc: [*:0]const u8 = switch (self.status) {
        .invalid_pattern => tr("Invalid regular expression"),
        .invalid_pages => tr("Invalid page range"),
        .empty_range => tr("Enter a page range"),
        .ok => blk: {
            if (!self.scan.hasCriteria()) break :blk tr("Enter text or select a preset to search");
            if (scanning) {
                const done: c_int = @intCast(self.scan.next_page);
                const all: c_int = @intCast(self.scan.pages.len);
                const found: c_int = @intCast(total);
                const msg = if (total == 0)
                    i18n.print(&desc_buf, tr("Scanning page %d of %d…"), .{ done, all })
                else
                    i18n.print(&desc_buf, tr("Scanning page %d of %d… (%d found)"), .{ done, all, found });
                break :blk msg.ptr;
            }
            if (total == 0) break :blk tr("No matches found");
            if (checked == total) {
                const msg = i18n.print(&desc_buf, i18n.trn("%d match found", "%d matches found", total), .{@as(c_int, @intCast(total))});
                break :blk msg.ptr;
            }
            const msg = i18n.print(&desc_buf, tr("%d of %d matches selected"), .{ @as(c_int, @intCast(checked)), @as(c_int, @intCast(total)) });
            break :blk msg.ptr;
        },
    };
    c.adw_preferences_group_set_description(self.matches_group, desc);
}

fn onDialogClosed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
    cast(*State, data.?).stopTimers();
}

fn scheduleScan(self: *State) void {
    self.stopTimers();
    self.debounce = c.g_timeout_add(DEBOUNCE_MS, &onDebounce, self);
}

fn onDebounce(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*State, data.?);
    self.debounce = 0;
    startScan(self);
    return c.G_SOURCE_REMOVE;
}

fn onCheckToggled(_: *c.GtkCheckButton, data: ?*anyopaque) callconv(.c) void {
    startScan(cast(*State, data.?));
}

fn startScan(self: *State) void {
    self.stopTimers();
    ui.clearStrings(self.results_model);
    self.checked_count = 0;
    self.status = prepareScan(self);
    if (self.scan.isRunning()) self.idle = c.g_idle_add(&onScanIdle, self);
    syncControls(self);
}

/// Load `scan` with the dialog's choices, leaving it without pages if there is nothing to scan
fn prepareScan(self: *State) Status {
    const choice = self.picker.choice();
    const pages_ok = self.picker.update(self.allocator);
    self.scan.configure(self.doc, ui.textOf(self.entry), self.options(), self.selectedPresets()) catch |err| return switch (err) {
        error.InvalidPattern => .invalid_pattern,
        error.OutOfMemory => .ok,
    };
    if (!pages_ok) {
        return if (choice.which == .range and choice.range_len == 0) .empty_range else .invalid_pages;
    }
    if (!self.scan.hasCriteria()) return .ok;
    self.scan.start(choice.pages(self.allocator, self.current_page, self.doc.pageCount()) orelse return .invalid_pages);
    return .ok;
}

fn onScanIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*State, data.?);
    const slice: ui.Slice = .short(self.io);

    const before = self.scan.hits.items.len;
    var added: usize = 0;
    while (self.scan.isRunning()) {
        added += self.scan.stepPage(self.doc);
        if (slice.over()) break;
    }
    self.checked_count += added;
    ui.spliceStrings(self.results_model, before, added);

    const running = self.scan.isRunning();
    if (!running) self.idle = 0;
    syncControls(self);
    return @intFromBool(running);
}

fn onRowSetup(_: *c.GtkSignalListItemFactory, object: *c.GObject, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*State, data.?);
    const item = cast(*c.GtkListItem, object);

    const row = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 10));
    const row_w = cast(*c.GtkWidget, row);
    c.gtk_widget_set_margin_start(row_w, 12);
    c.gtk_widget_set_margin_end(row_w, 12);
    c.gtk_widget_set_margin_top(row_w, 6);
    c.gtk_widget_set_margin_bottom(row_w, 6);

    const chk = cast(*c.GtkCheckButton, c.gtk_check_button_new());
    c.gtk_widget_set_valign(cast(*c.GtkWidget, chk), c.GTK_ALIGN_CENTER);
    c.g_object_set_data(cast(*c.GObject, chk), ITEM_KEY, item);
    ui.connect(chk, "toggled", &onRowToggled, self);
    c.gtk_box_append(row, cast(*c.GtkWidget, chk));

    const text_box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2));
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, text_box), 1);

    const title = cast(*c.GtkLabel, c.gtk_label_new(null));
    c.gtk_label_set_xalign(title, 0.0);
    c.gtk_label_set_ellipsize(title, c.PANGO_ELLIPSIZE_END);
    c.gtk_box_append(text_box, cast(*c.GtkWidget, title));

    const subtitle = cast(*c.GtkLabel, c.gtk_label_new(null));
    c.gtk_label_set_xalign(subtitle, 0.0);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, subtitle), "dim-label");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, subtitle), "caption");
    c.gtk_box_append(text_box, cast(*c.GtkWidget, subtitle));

    c.gtk_box_append(row, cast(*c.GtkWidget, text_box));
    c.gtk_list_item_set_child(item, row_w);
}

fn onRowBind(_: *c.GtkSignalListItemFactory, object: *c.GObject, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*State, data.?);
    const item = cast(*c.GtkListItem, object);
    const pos: usize = c.gtk_list_item_get_position(item);
    if (pos >= self.scan.hits.items.len) return;
    const hit = self.scan.hits.items[pos];

    const row = c.gtk_list_item_get_child(item) orelse return;
    const chk = cast(*c.GtkCheckButton, c.gtk_widget_get_first_child(row) orelse return);
    const text_box = c.gtk_widget_get_last_child(row) orelse return;
    const title = cast(*c.GtkLabel, c.gtk_widget_get_first_child(text_box) orelse return);
    const subtitle = cast(*c.GtkLabel, c.gtk_widget_get_last_child(text_box) orelse return);

    c.gtk_check_button_set_active(chk, @intFromBool(hit.checked));

    ui.setMatchSnippet(title, hit.match.context orelse "", hit.match.match_start, hit.match.match_len);

    var pbuf: [24]u8 = undefined;
    var sbuf: [128]u8 = undefined;
    const plabel = ui.pageLabel(self.doc, hit.match.page_index, &pbuf);
    const text = switch (hit.source) {
        .query => i18n.print(&sbuf, tr("Page %s"), .{plabel.ptr}),
        .preset => |p| i18n.print(&sbuf, tr("Page %s · %s"), .{ plabel.ptr, tr(presetLabel(p)) }),
    };
    c.gtk_label_set_text(subtitle, text.ptr);
}

fn onRowToggled(chk: *c.GtkCheckButton, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*State, data.?);
    const item = cast(*c.GtkListItem, c.g_object_get_data(cast(*c.GObject, chk), ITEM_KEY) orelse return);
    const pos: usize = c.gtk_list_item_get_position(item);
    if (pos >= self.scan.hits.items.len) return;
    const on = c.gtk_check_button_get_active(chk) != 0;
    if (self.scan.hits.items[pos].checked == on) return;
    self.scan.hits.items[pos].checked = on;
    if (on) self.checked_count += 1 else self.checked_count -= 1;
    syncControls(self);
}

fn onToggleAll(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*State, data.?);
    const total = self.scan.hits.items.len;
    if (total == 0) return;
    const target_on = self.checked_count < total;
    for (self.scan.hits.items) |*e| e.checked = target_on;
    self.checked_count = if (target_on) total else 0;
    const n: c.guint = @intCast(total);
    c.g_list_model_items_changed(cast(*c.GListModel, self.results_model), 0, n, n);
    syncControls(self);
}

fn onMarkClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*State, data.?);
    if (self.checked_count == 0) return;
    self.stopTimers();
    last_pages = self.picker.choice();

    const allocator = self.allocator;
    const batch = redact_patterns.buildTargets(allocator, self.scan.hits.items) catch return;
    defer batch.deinit(allocator);

    self.dialog.submit(self.on_mark, batch.targets);
}
