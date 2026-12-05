const std = @import("std");

/// Standard X11 / GDK keyval constants (from gdkkeysyms.h).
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

/// GDK modifier mask bits (from gdkenums.h).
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
    /// Organize Pages: the pages as a grid, to reorder, rotate, delete and insert
    organize_pages,
    /// Organize Pages, from the page the sidebar's menu was opened on (menu only)
    organize_at,
    /// The page the sidebar's menu was opened on, turned or deleted (menu only)
    page_rotate_cw,
    page_rotate_ccw,
    page_delete,
    /// The page the sidebar's menu was opened on, saved as a PDF, or PDFs inserted after
    /// it (menu only)
    page_extract,
    page_insert_file,
    /// Crop Margins, from the page the sidebar's menu was opened on, or the current page
    /// (menu only)
    page_crop,
    crop_pages,
    save_file,
    save_file_as,
    /// A compressed copy of the PDF, written to a file (menu only)
    compress_document,
    /// A copy with its annotations and form fields drawn into the pages (menu only)
    flatten_document,
    /// Every page written in another format (menu only)
    export_document,
    /// A copy of a broken PDF, written whole (menu only)
    repair_document,
    /// A copy with a password to open it, or restrictions (menu only)
    protect_document,
    /// A copy without the PDF's password (menu only)
    unprotect_document,
    print_document,
    toggle_annotate,
    undo,
    redo,
    open_search,
    search_next,
    search_prev,
    copy_selection,
    /// The selected annotation, to the clipboard
    cut,
    /// An annotation from the clipboard, at the pointer
    paste,
    /// An annotation from the clipboard, where it was, on the current page
    paste_in_place,
    focus_page_entry,
    toggle_fullscreen,
    toggle_chrome,
    toggle_sidebar,
    toggle_dark_mode,
    toggle_link_highlights,
    toggle_dual_page,
    toggle_continuous,
    // Menu-only page layout toggles
    toggle_odd_left,
    toggle_rtl,
    rotate_cw,
    rotate_ccw,
    history_back,
    history_forward,
    quit,
    show_shortcuts,
    show_properties,
    show_preferences,
    open_main_menu,
    // Menu-only actions (no key binding)
    highlight_selection,
    redact_selection,
    copy_annot,
    cut_annot,
    change_image,
    add_note,
    /// The visual signatures, to draw, import and delete
    manage_signatures,
    reply_annot,
    edit_annot,
    delete_annot,
    open_context_link,
    copy_context_link,
    copy_image,
    save_image,
    about,
    /// A bookmark where the page's menu was opened, or at the top of the view (menu only)
    add_bookmark,
    add_bookmark_here,
    /// The bookmark the outline's menu was opened on, changed (menu only)
    rename_bookmark,
    move_bookmark_up,
    move_bookmark_down,
    indent_bookmark,
    outdent_bookmark,
    delete_bookmark,

    /// What an action is, besides what it does
    pub const Info = struct {
        /// Its `win.*` action, for menus
        menu: ?[:0]const u8 = null,
        /// The `win.*` action shows a check mark, set with `menus.setToggle`
        toggle: bool = false,
        /// It needs a PDF: to annotate, to change the pages or the outline, or to write a
        /// PDF changed
        pdf: bool = false,
        /// It is taken while organizing pages, by the grid or the window, rather than
        /// being the page view's own
        organize: bool = false,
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
            .compress_document => .{ .menu = "compress", .pdf = true, .organize = true },
            .flatten_document => .{ .menu = "flatten", .pdf = true, .organize = true },
            .export_document => .{ .menu = "export", .organize = true },
            .repair_document => .{ .menu = "repair", .pdf = true, .organize = true },
            .protect_document => .{ .menu = "protect", .pdf = true, .organize = true },
            .unprotect_document => .{ .menu = "remove-password", .pdf = true, .organize = true },
            .print_document => .{ .menu = "print", .organize = true },
            .toggle_annotate => .{ .menu = "toggle-annotate", .pdf = true },
            .undo => .{ .menu = "undo", .organize = true },
            .redo => .{ .menu = "redo", .organize = true },
            .open_search => .{ .menu = "search" },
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

/// The action of key `keyval` pressed with modifiers `mods`, as the shortcuts list them:
/// with exactly those modifiers, or else without Shift, which typing a symbol may take,
/// as may a lowercase letter typed with Ctrl
pub fn mapKey(keyval: u32, mods: u32) Action {
    var key = keyval;
    var held = mods & (Mod.CONTROL | Mod.SHIFT | Mod.ALT);
    // Alt's keys are the same with Ctrl
    if (held & Mod.ALT != 0) held &= ~Mod.CONTROL;
    const capital = key >= 'A' and key <= 'Z';
    if (capital) key += 'a' - 'A';
    const letter = key >= 'a' and key <= 'z';
    // A letter typed alone is shifted as its case says, Caps Lock or not
    if (letter and held & Mod.CONTROL == 0) held &= ~Mod.SHIFT;
    if (capital) held |= Mod.SHIFT;
    for ([_]u32{ held, held & ~Mod.SHIFT }, 0..) |m, i| {
        if (i == 1 and letter and (capital or held & Mod.CONTROL == 0)) break;
        for (bindings) |b| if (b.keyval == key and b.mods == m) return b.action;
    }
    return .none;
}

const Binding = struct { keyval: u32, mods: u32, action: Action };

/// Every key the shortcuts bind, parsed from their accelerators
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

/// Each of the space-separated accelerators in `accels`, as gtk_accelerator_parse() reads
/// them, bound to `action`
fn parseAccels(comptime accels: []const u8, comptime action: Action) []const Binding {
    var list: []const Binding = &.{};
    var it = std.mem.tokenizeScalar(u8, accels, ' ');
    while (it.next()) |accel| {
        var rest = accel;
        var mods: u32 = 0;
        while (rest.len > 0 and rest[0] == '<') {
            const end = std.mem.indexOfScalar(u8, rest, '>').?;
            const name = rest[1..end];
            mods |= if (std.mem.eql(u8, name, "Control")) Mod.CONTROL else if (std.mem.eql(u8, name, "Shift")) Mod.SHIFT else if (std.mem.eql(u8, name, "Alt")) Mod.ALT else @compileError("modifier " ++ name);
            rest = rest[end + 1 ..];
        }
        list = list ++ .{Binding{ .keyval = @field(Key, rest), .mods = mods, .action = action }};
    }
    return list;
}

/// Keys bound besides those the shortcuts list: other ways to type them, and keys
/// listed together for several actions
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
    /// gtk_accelerator_parse() format; alternatives separated by spaces, the first
    /// shown in menus
    accel: [:0]const u8,
    subtitle: ?[*:0]const u8 = null,
    /// What the keys do, shown beside its menu item; .none when the view they are pressed
    /// in handles them
    action: Action = .none,
    /// Whether the window binds the keys to `action`, else the view they are pressed in
    bound: bool = true,
};

/// The keys, as the shortcuts dialog lists them: `mapKey` binds those with an action
pub const shortcut_sections = [_]struct { [*:0]const u8, []const Shortcut }{
    .{ "Document", &.{
        .{ .title = "Open", .accel = "<Control>o", .action = .open_file },
        .{ .title = "Save", .accel = "<Control>s", .action = .save_file },
        .{ .title = "Save As", .accel = "<Control><Shift>s", .action = .save_file_as },
        .{ .title = "Print", .accel = "<Control>p", .action = .print_document },
        .{ .title = "Properties", .accel = "<Alt>Return", .action = .show_properties },
        .{ .title = "Quit", .accel = "<Control>q <Control>w q", .action = .quit },
        .{ .title = "Main Menu", .accel = "F10", .action = .open_main_menu },
        .{ .title = "Preferences", .accel = "<Control>comma", .action = .show_preferences },
        .{ .title = "Keyboard Shortcuts", .accel = "<Control>question", .action = .show_shortcuts },
    } },
    .{ "Navigation", &.{
        .{ .title = "Scroll", .accel = "Up Down Left Right", .subtitle = "Or h, j, k and l" },
        .{ .title = "Half a Page Down", .accel = "d", .action = .half_page_down },
        .{ .title = "Half a Page Up", .accel = "u", .action = .half_page_up },
        .{ .title = "Screen Down", .accel = "Page_Down space f", .action = .page_down },
        .{ .title = "Screen Up", .accel = "Page_Up <Shift>space b", .action = .page_up },
        .{ .title = "Next Page", .accel = "n", .action = .next_page },
        .{ .title = "Previous Page", .accel = "p", .action = .prev_page },
        .{ .title = "First Page", .accel = "Home g", .action = .first_page },
        .{ .title = "Last Page", .accel = "End <Shift>g", .action = .last_page },
        .{ .title = "Go to Page", .accel = "<Control>l", .action = .focus_page_entry },
        .{ .title = "Back", .accel = "<Alt>Left bracketleft", .action = .history_back },
        .{ .title = "Forward", .accel = "<Alt>Right bracketright", .action = .history_forward },
    } },
    .{ "Search", &.{
        .{ .title = "Find", .accel = "<Control>f slash", .action = .open_search },
        .{ .title = "Next Match", .accel = "<Control>g F3", .action = .search_next },
        .{ .title = "Previous Match", .accel = "<Control><Shift>g <Shift>F3 <Shift>n", .action = .search_prev },
    } },
    .{ "View", &.{
        .{ .title = "Zoom In", .accel = "<Control>plus plus", .action = .zoom_in },
        .{ .title = "Zoom Out", .accel = "<Control>minus minus", .action = .zoom_out },
        .{ .title = "Actual Size", .accel = "<Control>0 0", .action = .zoom_reset },
        .{ .title = "Fit Width", .accel = "w s", .action = .zoom_fit_width },
        .{ .title = "Fit Page", .accel = "a", .action = .zoom_fit_page },
        .{ .title = "Continuous", .accel = "c", .action = .toggle_continuous },
        .{ .title = "Dual", .accel = "<Control>d <Shift>d", .action = .toggle_dual_page },
        .{ .title = "Dark Reading Mode", .accel = "i", .action = .toggle_dark_mode },
        .{ .title = "Highlight Links", .accel = "<Shift>l", .action = .toggle_link_highlights },
        .{ .title = "Rotate Clockwise", .accel = "r", .action = .rotate_cw },
        .{ .title = "Rotate Counter-Clockwise", .accel = "<Shift>r", .action = .rotate_ccw },
        .{ .title = "Sidebar", .accel = "<Control>b Tab", .action = .toggle_sidebar },
        .{ .title = "Headerbar", .accel = "<Control>h", .action = .toggle_chrome },
        .{ .title = "Fullscreen", .accel = "F11", .action = .toggle_fullscreen },
    } },
    .{ "Annotations", &.{
        .{ .title = "Annotation Toolbar", .accel = "e", .action = .toggle_annotate },
        .{ .title = "Undo", .accel = "<Control>z", .action = .undo },
        .{ .title = "Redo", .accel = "<Control><Shift>z <Control>y", .action = .redo },
        .{ .title = "Copy Selected Text or Annotation", .accel = "<Control>c", .action = .copy_selection },
        .{ .title = "Select Text in a Box", .accel = "", .subtitle = "Drag with Alt held: one column, or part of a table" },
        .{ .title = "Cut Selected Annotation", .accel = "<Control>x", .action = .cut },
        .{ .title = "Paste Annotation", .accel = "<Control>v", .subtitle = "At the pointer", .action = .paste },
        .{ .title = "Paste Annotation in Place", .accel = "<Control><Shift>v", .subtitle = "On the current page", .action = .paste_in_place },
        .{ .title = "Move Selected Annotation", .accel = "Up Down Left Right", .subtitle = "Shift: faster; Ctrl or Alt: by a pixel" },
        .{ .title = "Edit Selected Text", .accel = "Return" },
        .{ .title = "Delete Selected Annotation", .accel = "Delete BackSpace", .action = .delete_annot, .bound = false },
        .{ .title = "Finish Typing or Drawing", .accel = "Escape <Control>Return" },
    } },
    .{ "Organize Pages", &.{
        .{ .title = "Organize Pages", .accel = "<Control><Shift>o", .action = .organize_pages },
        .{ .title = "Select Pages", .accel = "Up Down Left Right Home End", .subtitle = "Shift: extend the selection; click with Ctrl or Shift: add to it" },
        .{ .title = "Select All Pages", .accel = "<Control>a" },
        .{ .title = "Move Pages", .accel = "", .subtitle = "Drag them between others; drop PDFs there to insert them" },
        .{ .title = "Rotate Selected Pages", .accel = "r <Shift>r" },
        .{ .title = "Delete Selected Pages", .accel = "Delete BackSpace" },
        .{ .title = "Thumbnail Size", .accel = "<Control>plus <Control>minus <Control>0" },
        .{ .title = "Open Page", .accel = "Return", .subtitle = "Or double-click it" },
        .{ .title = "Back to the Document", .accel = "Escape" },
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
    try std.testing.expectEqual(Action.quit, mapKey(Key.w, Mod.CONTROL));
}
