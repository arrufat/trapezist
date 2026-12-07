const std = @import("std");
const i18n = @import("i18n.zig");

/// From gdkkeysyms.h
pub const Key = struct {
    pub const BackSpace: u32 = 0xff08;
    pub const Tab: u32 = 0xff09;
    pub const Return: u32 = 0xff0d;
    pub const comma: u32 = 0x002c;
    pub const Escape: u32 = 0xff1b;
    pub const Home: u32 = 0xff50;
    pub const Left: u32 = 0xff51;
    pub const Up: u32 = 0xff52;
    pub const Right: u32 = 0xff53;
    pub const Down: u32 = 0xff54;
    pub const Page_Up: u32 = 0xff55;
    pub const Page_Down: u32 = 0xff56;
    pub const End: u32 = 0xff57;
    pub const KP_Enter: u32 = 0xff8d;
    pub const Delete: u32 = 0xffff;
    pub const F3: u32 = 0xffc0;
    pub const F10: u32 = 0xffc7;
    pub const F11: u32 = 0xffc8;

    pub const space: u32 = 0x0020;
    pub const plus: u32 = 0x002b;
    pub const minus: u32 = 0x002d;
    pub const slash: u32 = 0x002f;
    pub const question: u32 = 0x003f;
    const @"0": u32 = 0x0030;
    const equal: u32 = 0x003d;
    pub const bracketleft: u32 = 0x005b;
    pub const bracketright: u32 = 0x005d;
    const KP_Add: u32 = 0xffab;
    const KP_Subtract: u32 = 0xffad;
    const KP_0: u32 = 0xffb0;

    pub const D: u32 = 0x0044;
    pub const G: u32 = 0x0047;
    pub const L: u32 = 0x004c;
    pub const N: u32 = 0x004e;
    pub const O: u32 = 0x004f;
    pub const R: u32 = 0x0052;
    pub const S: u32 = 0x0053;
    pub const Z: u32 = 0x005a;
    pub const a: u32 = 0x0061;
    pub const b: u32 = 0x0062;
    pub const c: u32 = 0x0063;
    pub const d: u32 = 0x0064;
    pub const e: u32 = 0x0065;
    pub const f: u32 = 0x0066;
    pub const g: u32 = 0x0067;
    pub const h: u32 = 0x0068;
    pub const i: u32 = 0x0069;
    pub const j: u32 = 0x006a;
    pub const k: u32 = 0x006b;
    pub const l: u32 = 0x006c;
    pub const n: u32 = 0x006e;
    pub const o: u32 = 0x006f;
    pub const p: u32 = 0x0070;
    pub const q: u32 = 0x0071;
    pub const r: u32 = 0x0072;
    pub const s: u32 = 0x0073;
    pub const u: u32 = 0x0075;
    pub const v: u32 = 0x0076;
    pub const V: u32 = 0x0056;
    pub const w: u32 = 0x0077;
    pub const x: u32 = 0x0078;
    pub const y: u32 = 0x0079;
    pub const z: u32 = 0x007a;
};

/// From gdkenums.h
pub const Mod = struct {
    pub const SHIFT: u32 = 1 << 0;
    pub const CONTROL: u32 = 1 << 2;
    pub const ALT: u32 = 1 << 3;
};

pub const Action = enum {
    none,
    scroll_down,
    scroll_up,
    scroll_left,
    scroll_right,
    half_page_down,
    half_page_up,
    page_down,
    page_up,
    next_page,
    prev_page,
    first_page,
    last_page,
    zoom_in,
    zoom_out,
    zoom_reset,
    zoom_fit_width,
    zoom_fit_page,
    open_file,
    organize_pages,
    /// From the sidebar menu's page (menu only)
    organize_at,
    /// On the sidebar menu's page (menu only)
    page_rotate_cw,
    page_rotate_ccw,
    page_delete,
    /// On the sidebar menu's page (menu only)
    page_extract,
    page_insert_file,
    /// From the sidebar menu's page, or the current one (menu only)
    page_crop,
    crop_pages,
    save_file,
    save_file_as,
    /// Menu only, like the tools below
    merge_documents,
    split_document,
    compress_document,
    flatten_document,
    export_document,
    repair_document,
    protect_document,
    unprotect_document,
    print_document,
    toggle_annotate,
    undo,
    redo,
    open_search,
    /// On the start page, in the recent documents
    search_text,
    search_next,
    search_prev,
    copy_selection,
    cut,
    /// At the pointer
    paste,
    /// At the same spot, on the current page
    paste_in_place,
    focus_page_entry,
    toggle_fullscreen,
    toggle_chrome,
    toggle_sidebar,
    toggle_dark_mode,
    toggle_link_highlights,
    toggle_dual_page,
    toggle_continuous,
    // Menu only
    toggle_odd_left,
    toggle_rtl,
    rotate_cw,
    rotate_ccw,
    history_back,
    history_forward,
    close_document,
    quit,
    show_shortcuts,
    show_properties,
    show_preferences,
    open_main_menu,
    // Menu only
    highlight_selection,
    redact_selection,
    copy_annot,
    cut_annot,
    change_image,
    add_note,
    manage_signatures,
    reply_annot,
    edit_annot,
    delete_annot,
    open_context_link,
    copy_context_link,
    copy_image,
    save_image,
    about,
    /// At the page menu's page, or the top of the view (menu only)
    add_bookmark,
    add_bookmark_here,
    /// On the outline menu's bookmark (menu only)
    rename_bookmark,
    move_bookmark_up,
    move_bookmark_down,
    indent_bookmark,
    outdent_bookmark,
    delete_bookmark,

    pub const Info = struct {
        /// `win.*` action name, for menus
        menu: ?[:0]const u8 = null,
        /// Shows a check mark, set with `menus.setToggle`
        toggle: bool = false,
        /// Needs a PDF
        pdf: bool = false,
        /// Still active while organizing pages
        organize: bool = false,
        /// Also runs on files from the start page, with no document open
        files: bool = false,
    };

    pub fn info(a: Action) Info {
        return switch (a) {
            .none => .{},
            .scroll_down => .{},
            .scroll_up => .{},
            .scroll_left => .{},
            .scroll_right => .{},
            .half_page_down => .{},
            .half_page_up => .{},
            .page_down => .{},
            .page_up => .{},
            .next_page => .{},
            .prev_page => .{},
            .first_page => .{},
            .last_page => .{},
            .zoom_in => .{ .menu = "zoom-in", .organize = true },
            .zoom_out => .{ .menu = "zoom-out", .organize = true },
            .zoom_reset => .{ .menu = "zoom-reset", .organize = true },
            .zoom_fit_width => .{ .menu = "fit-width", .organize = true },
            .zoom_fit_page => .{ .menu = "fit-page", .organize = true },
            .open_file => .{ .menu = "open", .organize = true },
            .organize_pages => .{ .menu = "organize-pages", .toggle = true, .pdf = true, .organize = true },
            .organize_at => .{ .menu = "organize-at", .pdf = true, .organize = true },
            .page_rotate_cw => .{ .menu = "page-rotate-cw", .pdf = true, .organize = true },
            .page_rotate_ccw => .{ .menu = "page-rotate-ccw", .pdf = true, .organize = true },
            .page_delete => .{ .menu = "page-delete", .pdf = true, .organize = true },
            .page_extract => .{ .menu = "page-extract", .pdf = true, .organize = true },
            .page_insert_file => .{ .menu = "page-insert-file", .pdf = true, .organize = true },
            .page_crop => .{ .menu = "page-crop", .pdf = true, .organize = true },
            .crop_pages => .{ .menu = "crop-pages", .pdf = true },
            .save_file => .{ .menu = "save", .organize = true },
            .save_file_as => .{ .menu = "save-as", .organize = true },
            .merge_documents => .{ .menu = "merge", .pdf = true, .organize = true, .files = true },
            .split_document => .{ .menu = "split", .pdf = true, .organize = true, .files = true },
            .compress_document => .{ .menu = "compress", .pdf = true, .organize = true, .files = true },
            .flatten_document => .{ .menu = "flatten", .pdf = true, .organize = true, .files = true },
            .export_document => .{ .menu = "export", .organize = true, .files = true },
            .repair_document => .{ .menu = "repair", .pdf = true, .organize = true, .files = true },
            .protect_document => .{ .menu = "protect", .pdf = true, .organize = true, .files = true },
            .unprotect_document => .{ .menu = "remove-password", .pdf = true, .organize = true, .files = true },
            .print_document => .{ .menu = "print", .organize = true },
            .toggle_annotate => .{ .menu = "toggle-annotate", .pdf = true },
            .undo => .{ .menu = "undo", .organize = true },
            .redo => .{ .menu = "redo", .organize = true },
            .open_search => .{ .menu = "search" },
            .search_text => .{ .menu = "search-text" },
            .search_next => .{},
            .search_prev => .{},
            .copy_selection => .{ .menu = "copy" },
            .cut => .{ .pdf = true },
            .paste => .{ .menu = "paste", .pdf = true },
            .paste_in_place => .{ .pdf = true },
            .focus_page_entry => .{ .organize = true },
            .toggle_fullscreen => .{ .menu = "fullscreen", .organize = true },
            .toggle_chrome => .{ .menu = "toggle-chrome", .organize = true },
            .toggle_sidebar => .{ .organize = true },
            .toggle_dark_mode => .{ .menu = "dark-mode", .toggle = true, .organize = true },
            .toggle_link_highlights => .{ .menu = "highlight-links", .toggle = true },
            .toggle_dual_page => .{ .menu = "dual-page", .toggle = true },
            .toggle_continuous => .{ .menu = "continuous", .toggle = true },
            .toggle_odd_left => .{ .menu = "odd-left", .toggle = true },
            .toggle_rtl => .{ .menu = "rtl", .toggle = true },
            .rotate_cw => .{ .menu = "rotate-cw", .organize = true },
            .rotate_ccw => .{ .menu = "rotate-ccw", .organize = true },
            .history_back => .{ .menu = "history-back" },
            .history_forward => .{ .menu = "history-forward" },
            .close_document => .{ .menu = "close-document", .organize = true },
            .quit => .{ .organize = true },
            .show_shortcuts => .{ .menu = "shortcuts", .organize = true },
            .show_properties => .{ .menu = "properties", .organize = true },
            .show_preferences => .{ .menu = "preferences", .organize = true },
            .open_main_menu => .{ .organize = true },
            .highlight_selection => .{ .menu = "highlight-selection", .pdf = true },
            .redact_selection => .{ .menu = "redact-selection", .pdf = true },
            .copy_annot => .{ .menu = "copy-annot", .pdf = true },
            .cut_annot => .{ .menu = "cut-annot", .pdf = true },
            .change_image => .{ .menu = "change-image", .pdf = true },
            .add_note => .{ .menu = "add-note", .pdf = true },
            .manage_signatures => .{ .menu = "manage-signatures" },
            .reply_annot => .{ .menu = "reply-annot", .pdf = true },
            .edit_annot => .{ .menu = "edit-annot", .pdf = true },
            .delete_annot => .{ .menu = "delete-annot", .pdf = true },
            .open_context_link => .{ .menu = "open-context-link" },
            .copy_context_link => .{ .menu = "copy-context-link" },
            .copy_image => .{ .menu = "copy-image" },
            .save_image => .{ .menu = "save-image" },
            .about => .{ .menu = "about", .organize = true },
            .add_bookmark => .{ .menu = "add-bookmark", .pdf = true },
            .add_bookmark_here => .{ .menu = "add-bookmark-here", .pdf = true },
            .rename_bookmark => .{ .menu = "rename-bookmark" },
            .move_bookmark_up => .{ .menu = "move-bookmark-up" },
            .move_bookmark_down => .{ .menu = "move-bookmark-down" },
            .indent_bookmark => .{ .menu = "indent-bookmark" },
            .outdent_bookmark => .{ .menu = "outdent-bookmark" },
            .delete_bookmark => .{ .menu = "delete-bookmark" },
        };
    }
};

/// Matches exact modifiers, else without Shift, which symbols and Ctrl+letter may add
pub fn mapKey(keyval: u32, mods: u32) Action {
    var key = keyval;
    var held = mods & (Mod.CONTROL | Mod.SHIFT | Mod.ALT);
    // Ctrl+Alt+X acts as Alt+X
    if (held & Mod.ALT != 0) held &= ~Mod.CONTROL;
    const capital = key >= 'A' and key <= 'Z';
    if (capital) key += 'a' - 'A';
    const letter = key >= 'a' and key <= 'z';
    // Without Ctrl, a letter's case already says Shift, Caps Lock or not
    if (letter and held & Mod.CONTROL == 0) held &= ~Mod.SHIFT;
    if (capital) held |= Mod.SHIFT;
    for ([_]u32{ held, held & ~Mod.SHIFT }, 0..) |m, i| {
        if (i == 1 and letter and (capital or held & Mod.CONTROL == 0)) break;
        for (bindings) |b| if (b.keyval == key and b.mods == m) return b.action;
    }
    return .none;
}

const Binding = struct { keyval: u32, mods: u32, action: Action };

const bindings = blk: {
    @setEvalBranchQuota(200_000);
    var list: []const Binding = &.{};
    for (shortcut_sections) |sec| for (sec[1]) |sc| if (sc.action != .none and sc.bound) {
        list = list ++ parseAccels(sc.accel, sc.action);
    };
    for (unlisted) |u| list = list ++ parseAccels(u[0], u[1]);
    const out = list[0..list.len].*;
    break :blk out;
};

/// `accels` is space-separated, in gtk_accelerator_parse() format
fn parseAccels(comptime accels: []const u8, comptime action: Action) []const Binding {
    var list: []const Binding = &.{};
    var it = std.mem.tokenizeScalar(u8, accels, ' ');
    while (it.next()) |accel| {
        var rest = accel;
        var mods: u32 = 0;
        while (rest.len > 0 and rest[0] == '<') {
            const end = std.mem.findScalar(u8, rest, '>').?;
            const name = rest[1..end];
            mods |= if (std.mem.eql(u8, name, "Control")) Mod.CONTROL else if (std.mem.eql(u8, name, "Shift")) Mod.SHIFT else if (std.mem.eql(u8, name, "Alt")) Mod.ALT else @compileError("modifier " ++ name);
            rest = rest[end + 1 ..];
        }
        list = list ++ .{Binding{ .keyval = @field(Key, rest), .mods = mods, .action = action }};
    }
    return list;
}

/// Bindings the shortcuts dialog doesn't list: alternate spellings, and keys shared by
/// several listed actions
const unlisted = [_]struct { []const u8, Action }{
    .{ "Down j", .scroll_down },
    .{ "Up k", .scroll_up },
    .{ "Left h", .scroll_left },
    .{ "Right l", .scroll_right },
    .{ "equal KP_Add <Control>equal <Control>KP_Add", .zoom_in },
    .{ "KP_Subtract <Control>KP_Subtract", .zoom_out },
    .{ "KP_0 <Control>KP_0", .zoom_reset },
    // Ctrl+?, which some layouts report as Ctrl+Shift+/
    .{ "<Control><Shift>slash", .show_shortcuts },
};

pub const Shortcut = struct {
    title: [*:0]const u8,
    /// Space-separated gtk_accelerator_parse() strings; menus show the first
    accel: [:0]const u8,
    subtitle: ?[*:0]const u8 = null,
    /// .none when the focused view handles the keys
    action: Action = .none,
    /// Else the focused view handles them
    bound: bool = true,
};

/// As the shortcuts dialog lists them, marked for translation; `mapKey` binds those with
/// an action
pub const shortcut_sections = [_]struct { [*:0]const u8, []const Shortcut }{
    .{ i18n.mark("Document"), &.{
        .{ .title = i18n.mark("Open"), .accel = "<Control>o", .action = .open_file },
        .{ .title = i18n.mark("Save"), .accel = "<Control>s", .action = .save_file },
        .{ .title = i18n.mark("Save As"), .accel = "<Control><Shift>s", .action = .save_file_as },
        .{ .title = i18n.mark("Print"), .accel = "<Control>p", .action = .print_document },
        .{ .title = i18n.mark("Properties"), .accel = "<Alt>Return", .action = .show_properties },
        .{ .title = i18n.mark("Close Document"), .subtitle = i18n.mark("Back to the recent documents"), .accel = "<Control>w", .action = .close_document },
        .{ .title = i18n.mark("Quit"), .accel = "<Control>q q", .action = .quit },
        .{ .title = i18n.mark("Main Menu"), .accel = "F10", .action = .open_main_menu },
        .{ .title = i18n.mark("Preferences"), .accel = "<Control>comma", .action = .show_preferences },
        .{ .title = i18n.mark("Keyboard Shortcuts"), .accel = "<Control>question", .action = .show_shortcuts },
    } },
    .{ i18n.mark("Navigation"), &.{
        .{ .title = i18n.mark("Scroll"), .accel = "Up Down Left Right", .subtitle = i18n.mark("Or h, j, k and l") },
        .{ .title = i18n.mark("Half a Page Down"), .accel = "d", .action = .half_page_down },
        .{ .title = i18n.mark("Half a Page Up"), .accel = "u", .action = .half_page_up },
        .{ .title = i18n.mark("Screen Down"), .accel = "Page_Down space f", .action = .page_down },
        .{ .title = i18n.mark("Screen Up"), .accel = "Page_Up <Shift>space b", .action = .page_up },
        .{ .title = i18n.mark("Next Page"), .accel = "n", .action = .next_page },
        .{ .title = i18n.mark("Previous Page"), .accel = "p", .action = .prev_page },
        .{ .title = i18n.mark("First Page"), .accel = "Home g", .action = .first_page },
        .{ .title = i18n.mark("Last Page"), .accel = "End <Shift>g", .action = .last_page },
        .{ .title = i18n.mark("Go to Page"), .accel = "<Control>l", .action = .focus_page_entry },
        .{ .title = i18n.mark("Back"), .accel = "<Alt>Left bracketleft", .action = .history_back },
        .{ .title = i18n.mark("Forward"), .accel = "<Alt>Right bracketright", .action = .history_forward },
    } },
    .{ i18n.mark("Search"), &.{
        .{ .title = i18n.mark("Find"), .accel = "<Control>f slash", .action = .open_search },
        .{ .title = i18n.mark("Search Text in Recent Documents"), .accel = "<Control><Shift>f", .action = .search_text },
        .{ .title = i18n.mark("Next Match"), .accel = "<Control>g F3", .action = .search_next },
        .{ .title = i18n.mark("Previous Match"), .accel = "<Control><Shift>g <Shift>F3 <Shift>n", .action = .search_prev },
    } },
    .{ i18n.mark("View"), &.{
        .{ .title = i18n.mark("Zoom In"), .accel = "<Control>plus plus", .action = .zoom_in },
        .{ .title = i18n.mark("Zoom Out"), .accel = "<Control>minus minus", .action = .zoom_out },
        .{ .title = i18n.mark("Actual Size"), .accel = "<Control>0 0", .action = .zoom_reset },
        .{ .title = i18n.mark("Fit Width"), .accel = "w s", .action = .zoom_fit_width },
        .{ .title = i18n.mark("Fit Page"), .accel = "a", .action = .zoom_fit_page },
        .{ .title = i18n.mark("Continuous Scrolling"), .accel = "c", .action = .toggle_continuous },
        .{ .title = i18n.mark("Dual Page"), .accel = "<Control>d <Shift>d", .action = .toggle_dual_page },
        .{ .title = i18n.mark("Dark Reading Mode"), .accel = "i", .action = .toggle_dark_mode },
        .{ .title = i18n.mark("Highlight Links"), .accel = "<Shift>l", .action = .toggle_link_highlights },
        .{ .title = i18n.mark("Rotate Right"), .accel = "r", .action = .rotate_cw },
        .{ .title = i18n.mark("Rotate Left"), .accel = "<Shift>r", .action = .rotate_ccw },
        .{ .title = i18n.mark("Toggle Sidebar"), .accel = "<Control>b Tab", .action = .toggle_sidebar },
        .{ .title = i18n.mark("Toggle Header Bar"), .accel = "<Control>h", .action = .toggle_chrome },
        .{ .title = i18n.mark("Fullscreen"), .accel = "F11", .action = .toggle_fullscreen },
    } },
    .{ i18n.mark("Annotations"), &.{
        .{ .title = i18n.mark("Annotation Toolbar"), .accel = "e", .action = .toggle_annotate },
        .{ .title = i18n.mark("Undo"), .accel = "<Control>z", .action = .undo },
        .{ .title = i18n.mark("Redo"), .accel = "<Control><Shift>z <Control>y", .action = .redo },
        .{ .title = i18n.mark("Copy Selected Text or Annotation"), .accel = "<Control>c", .action = .copy_selection },
        .{ .title = i18n.mark("Select Text in a Box"), .accel = "", .subtitle = i18n.mark("Drag with Alt held, for a column or part of a table") },
        .{ .title = i18n.mark("Cut Selected Annotation"), .accel = "<Control>x", .action = .cut },
        .{ .title = i18n.mark("Paste Annotation"), .accel = "<Control>v", .subtitle = i18n.mark("At the pointer"), .action = .paste },
        .{ .title = i18n.mark("Paste Annotation in Place"), .accel = "<Control><Shift>v", .subtitle = i18n.mark("On the current page"), .action = .paste_in_place },
        .{ .title = i18n.mark("Move Selected Annotation"), .accel = "Up Down Left Right", .subtitle = i18n.mark("Shift moves faster, Ctrl or Alt by a pixel") },
        .{ .title = i18n.mark("Draw a Polygon"), .accel = "", .subtitle = i18n.mark("Click each corner, double-click to close") },
        .{ .title = i18n.mark("Edit Selected Text"), .accel = "Return" },
        .{ .title = i18n.mark("Delete Selected Annotation"), .accel = "Delete BackSpace", .action = .delete_annot, .bound = false },
        .{ .title = i18n.mark("Finish Typing or Drawing"), .accel = "Escape <Control>Return" },
    } },
    .{ i18n.mark("Organize Pages"), &.{
        .{ .title = i18n.mark("Organize Pages"), .accel = "<Control><Shift>o", .action = .organize_pages },
        .{ .title = i18n.mark("Select Pages"), .accel = "Up Down Left Right Home End", .subtitle = i18n.mark("Shift extends the selection, Ctrl or Shift click adds to it") },
        .{ .title = i18n.mark("Select All Pages"), .accel = "<Control>a" },
        .{ .title = i18n.mark("Move Pages"), .accel = "", .subtitle = i18n.mark("Drag them, or drop PDFs between pages to insert them") },
        .{ .title = i18n.mark("Rotate Selected Pages"), .accel = "r <Shift>r" },
        .{ .title = i18n.mark("Delete Selected Pages"), .accel = "Delete BackSpace" },
        .{ .title = i18n.mark("Thumbnail Size"), .accel = "<Control>plus <Control>minus <Control>0" },
        .{ .title = i18n.mark("Open Page"), .accel = "Return", .subtitle = i18n.mark("Or double-click it") },
        .{ .title = i18n.mark("Back to the Document"), .accel = "Escape" },
    } },
};

// ---------------- Unit Tests ----------------

test "keymap vim and desktop bindings" {
    try std.testing.expectEqual(Action.show_shortcuts, mapKey(Key.question, Mod.CONTROL | Mod.SHIFT));
    try std.testing.expectEqual(Action.show_shortcuts, mapKey(Key.slash, Mod.CONTROL | Mod.SHIFT));
    try std.testing.expectEqual(Action.open_main_menu, mapKey(Key.F10, 0));
    try std.testing.expectEqual(Action.toggle_continuous, mapKey(Key.c, 0));
    try std.testing.expectEqual(Action.show_properties, mapKey(Key.Return, Mod.ALT));
    try std.testing.expectEqual(Action.show_preferences, mapKey(Key.comma, Mod.CONTROL));
    try std.testing.expectEqual(Action.copy_selection, mapKey(Key.c, Mod.CONTROL));
    try std.testing.expectEqual(Action.scroll_down, mapKey(Key.j, 0));
    try std.testing.expectEqual(Action.scroll_up, mapKey(Key.Up, 0));
    try std.testing.expectEqual(Action.page_down, mapKey(Key.space, 0));
    try std.testing.expectEqual(Action.page_up, mapKey(Key.space, Mod.SHIFT));
    try std.testing.expectEqual(Action.first_page, mapKey(Key.g, 0));
    try std.testing.expectEqual(Action.last_page, mapKey(Key.G, Mod.SHIFT));
    try std.testing.expectEqual(Action.zoom_fit_width, mapKey(Key.s, 0));
    try std.testing.expectEqual(Action.zoom_fit_page, mapKey(Key.a, 0));
    try std.testing.expectEqual(Action.open_file, mapKey(Key.o, Mod.CONTROL));
    try std.testing.expectEqual(Action.organize_pages, mapKey(Key.O, Mod.CONTROL | Mod.SHIFT));
    try std.testing.expectEqual(Action.save_file, mapKey(Key.s, Mod.CONTROL));
    try std.testing.expectEqual(Action.save_file_as, mapKey(Key.s, Mod.CONTROL | Mod.SHIFT));
    try std.testing.expectEqual(Action.save_file_as, mapKey(Key.S, Mod.CONTROL | Mod.SHIFT));
    try std.testing.expectEqual(Action.toggle_annotate, mapKey(Key.e, 0));
    try std.testing.expectEqual(Action.undo, mapKey(Key.z, Mod.CONTROL));
    try std.testing.expectEqual(Action.redo, mapKey(Key.z, Mod.CONTROL | Mod.SHIFT));
    try std.testing.expectEqual(Action.redo, mapKey(Key.Z, Mod.CONTROL | Mod.SHIFT));
    try std.testing.expectEqual(Action.redo, mapKey(Key.y, Mod.CONTROL));
    try std.testing.expectEqual(Action.toggle_chrome, mapKey(Key.h, Mod.CONTROL));
    try std.testing.expectEqual(Action.quit, mapKey(Key.q, 0));
    try std.testing.expectEqual(Action.close_document, mapKey(Key.w, Mod.CONTROL));
}
