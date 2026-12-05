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

    /// Whether it needs a PDF: to annotate, to change the pages or the outline, or to
    /// write a PDF changed
    pub fn pdfOnly(a: Action) bool {
        return switch (a) {
            .toggle_annotate, .cut, .paste, .paste_in_place, .highlight_selection, .redact_selection => true,
            .copy_annot, .cut_annot, .change_image, .add_note, .reply_annot, .edit_annot, .delete_annot => true,
            .organize_pages, .organize_at, .page_rotate_cw, .page_rotate_ccw, .page_delete, .page_extract, .page_insert_file => true,
            .page_crop, .crop_pages, .add_bookmark, .add_bookmark_here => true,
            .compress_document, .flatten_document, .repair_document, .protect_document, .unprotect_document => true,
            else => false,
        };
    }

    /// Whether it is taken while organizing pages, by the grid or the window, rather than
    /// being the page view's own
    pub fn inOrganize(a: Action) bool {
        return switch (a) {
            .zoom_in, .zoom_out, .zoom_reset, .zoom_fit_width, .zoom_fit_page, .rotate_cw, .rotate_ccw => true,
            .open_file, .organize_pages, .organize_at, .page_rotate_cw, .page_rotate_ccw, .page_delete, .page_extract, .page_insert_file, .page_crop => true,
            .save_file, .save_file_as, .compress_document, .flatten_document, .export_document, .repair_document, .protect_document, .unprotect_document, .print_document, .undo, .redo => true,
            .toggle_fullscreen, .toggle_chrome, .toggle_sidebar, .toggle_dark_mode, .focus_page_entry => true,
            .quit, .show_shortcuts, .show_properties, .show_preferences, .open_main_menu, .about => true,
            else => false,
        };
    }
};

/// Map a GDK keyval + modifier mask to a viewer Action.
/// Supports both Vim-style bindings and standard desktop shortcuts.
pub fn mapKey(keyval: u32, mods: u32) Action {
    const ctrl = (mods & Mod.CONTROL) != 0;
    const shift = (mods & Mod.SHIFT) != 0;
    const alt = (mods & Mod.ALT) != 0;

    if (alt) {
        return switch (keyval) {
            Key.Left => .history_back,
            Key.Right => .history_forward,
            Key.Return => .show_properties,
            else => .none,
        };
    }

    if (ctrl) {
        return switch (keyval) {
            Key.o => if (shift) .organize_pages else .open_file,
            Key.O => .organize_pages,
            Key.s => if (shift) .save_file_as else .save_file,
            Key.S => .save_file_as,
            Key.z => if (shift) .redo else .undo,
            Key.Z, Key.y => .redo,
            Key.p => .print_document,
            Key.c => .copy_selection,
            Key.x => .cut,
            Key.v => if (shift) .paste_in_place else .paste,
            Key.V => .paste_in_place,
            Key.d => .toggle_dual_page,
            Key.f => .open_search,
            Key.g => if (shift) .search_prev else .search_next,
            Key.G => .search_prev,
            Key.l => .focus_page_entry,
            Key.comma => .show_preferences,
            Key.h => .toggle_chrome,
            Key.b => .toggle_sidebar,
            Key.q, Key.w => .quit,
            // Ctrl+?, which some layouts report as Ctrl+Shift+/
            Key.question => .show_shortcuts,
            Key.slash => if (shift) .show_shortcuts else .none,
            Key.plus, Key.equal, Key.KP_Add => .zoom_in,
            Key.minus, Key.KP_Subtract => .zoom_out,
            Key.@"0", Key.KP_0 => .zoom_reset,
            else => .none,
        };
    }

    return switch (keyval) {
        Key.j, Key.Down => .scroll_down,
        Key.k, Key.Up => .scroll_up,
        Key.h, Key.Left => .scroll_left,
        Key.l, Key.Right => .scroll_right,
        Key.d => .half_page_down,
        Key.u => .half_page_up,
        Key.f, Key.Page_Down => .page_down,
        Key.b, Key.Page_Up => .page_up,
        Key.space => if (shift) .page_up else .page_down,
        Key.n => .next_page,
        Key.N => .search_prev,
        Key.p => .prev_page,
        Key.slash => .open_search,
        Key.F3 => if (shift) .search_prev else .search_next,
        Key.g, Key.Home => .first_page,
        Key.G, Key.End => .last_page,
        Key.plus, Key.equal, Key.KP_Add => .zoom_in,
        Key.minus, Key.KP_Subtract => .zoom_out,
        Key.@"0", Key.KP_0 => .zoom_reset,
        Key.s, Key.w => .zoom_fit_width,
        Key.a => .zoom_fit_page,
        Key.F10 => .open_main_menu,
        Key.F11 => .toggle_fullscreen,
        Key.Tab => .toggle_sidebar,
        Key.i => .toggle_dark_mode,
        Key.L => .toggle_link_highlights,
        Key.e => .toggle_annotate,
        Key.D => .toggle_dual_page,
        Key.c => .toggle_continuous,
        Key.r => .rotate_cw,
        Key.R => .rotate_ccw,
        Key.bracketleft => .history_back,
        Key.bracketright => .history_forward,
        Key.q => .quit,
        else => .none,
    };
}

pub const Shortcut = struct {
    title: [*:0]const u8,
    /// gtk_accelerator_parse() format; alternatives separated by spaces, the first
    /// shown in menus
    accel: [:0]const u8,
    subtitle: ?[*:0]const u8 = null,
    /// The menu item it is shown beside, if any
    action: Action = .none,
};

/// The keys `mapKey` knows, as the shortcuts dialog lists them
pub const shortcut_sections = [_]struct { [*:0]const u8, []const Shortcut }{
    .{ "Document", &.{
        .{ .title = "Open", .accel = "<Control>o", .action = .open_file },
        .{ .title = "Save", .accel = "<Control>s", .action = .save_file },
        .{ .title = "Save As", .accel = "<Control><Shift>s", .action = .save_file_as },
        .{ .title = "Print", .accel = "<Control>p", .action = .print_document },
        .{ .title = "Properties", .accel = "<Alt>Return", .action = .show_properties },
        .{ .title = "Quit", .accel = "<Control>q <Control>w q" },
        .{ .title = "Main Menu", .accel = "F10" },
        .{ .title = "Preferences", .accel = "<Control>comma", .action = .show_preferences },
        .{ .title = "Keyboard Shortcuts", .accel = "<Control>question", .action = .show_shortcuts },
    } },
    .{ "Navigation", &.{
        .{ .title = "Scroll", .accel = "Up Down Left Right", .subtitle = "Or h, j, k and l" },
        .{ .title = "Half a Page Down", .accel = "d" },
        .{ .title = "Half a Page Up", .accel = "u" },
        .{ .title = "Screen Down", .accel = "Page_Down space f" },
        .{ .title = "Screen Up", .accel = "Page_Up <Shift>space b" },
        .{ .title = "Next Page", .accel = "n" },
        .{ .title = "Previous Page", .accel = "p" },
        .{ .title = "First Page", .accel = "Home g" },
        .{ .title = "Last Page", .accel = "End <Shift>g" },
        .{ .title = "Go to Page", .accel = "<Control>l" },
        .{ .title = "Back", .accel = "<Alt>Left bracketleft", .action = .history_back },
        .{ .title = "Forward", .accel = "<Alt>Right bracketright", .action = .history_forward },
    } },
    .{ "Search", &.{
        .{ .title = "Find", .accel = "<Control>f slash", .action = .open_search },
        .{ .title = "Next Match", .accel = "<Control>g F3" },
        .{ .title = "Previous Match", .accel = "<Control><Shift>g <Shift>F3 <Shift>n" },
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
        .{ .title = "Sidebar", .accel = "<Control>b Tab" },
        .{ .title = "Headerbar", .accel = "<Control>h", .action = .toggle_chrome },
        .{ .title = "Fullscreen", .accel = "F11", .action = .toggle_fullscreen },
    } },
    .{ "Annotations", &.{
        .{ .title = "Annotation Toolbar", .accel = "e" },
        .{ .title = "Undo", .accel = "<Control>z" },
        .{ .title = "Redo", .accel = "<Control><Shift>z <Control>y" },
        .{ .title = "Copy Selected Text or Annotation", .accel = "<Control>c", .action = .copy_selection },
        .{ .title = "Select Text in a Box", .accel = "", .subtitle = "Drag with Alt held: one column, or part of a table" },
        .{ .title = "Cut Selected Annotation", .accel = "<Control>x" },
        .{ .title = "Paste Annotation", .accel = "<Control>v", .subtitle = "At the pointer" },
        .{ .title = "Paste Annotation in Place", .accel = "<Control><Shift>v", .subtitle = "On the current page" },
        .{ .title = "Move Selected Annotation", .accel = "Up Down Left Right", .subtitle = "Shift: faster; Ctrl or Alt: by a pixel" },
        .{ .title = "Edit Selected Text", .accel = "Return" },
        .{ .title = "Delete Selected Annotation", .accel = "Delete BackSpace", .action = .delete_annot },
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
