//! The `win.*` actions and their keys, as the shortcuts dialog lists them. `shortcuts.zig`
//! hands the keys to GTK, each in its `Scope`

const std = @import("std");
const i18n = @import("i18n.zig");
const recognize = @import("recognize.zig");
const signing = @import("core").signing;

pub const Action = enum {
    none,
    scroll_down,
    scroll_up,
    scroll_left,
    scroll_right,
    scroll_left_edge,
    scroll_right_edge,
    half_page_down,
    half_page_up,
    page_down,
    page_up,
    next_page,
    step_next_page,
    prev_page,
    first_page,
    last_page,
    next_chapter,
    prev_chapter,
    follow_links,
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
    page_numbering,
    page_watermark,
    page_bates_numbers,
    page_recognize_text,
    page_remove_recognized_text,
    crop_pages,
    recognize_text,
    number_pages,
    remove_recognized_text,
    add_watermark,
    add_bates_numbers,
    find_and_redact,
    save_file,
    save_file_as,
    export_form_data,
    import_form_data,
    /// Menu only, like the tools below
    merge_documents,
    split_document,
    compare_documents,
    next_change,
    prev_change,
    review_change,
    save_comparison_report,
    compress_document,
    flatten_document,
    n_up_document,
    cut_document,
    poster_document,
    export_document,
    repair_document,
    protect_document,
    unprotect_document,
    print_document,
    toggle_annotate,
    undo,
    redo,
    open_search,
    open_search_backward,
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
    start_presentation,
    toggle_chrome,
    toggle_sidebar,
    focus_sidebar,
    toggle_dark_mode,
    toggle_link_highlights,
    toggle_dual_page,
    toggle_continuous,
    // Menu only
    toggle_odd_left,
    toggle_rtl,
    show_list,
    show_grid,
    rotate_cw,
    rotate_ccw,
    history_back,
    history_forward,
    close_document,
    new_window,
    new_tab,
    tab_overview,
    next_tab,
    prev_tab,
    move_tab_left,
    move_tab_right,
    tab_1,
    tab_2,
    tab_3,
    tab_4,
    tab_5,
    tab_6,
    tab_7,
    tab_8,
    tab_last,
    quit,
    show_shortcuts,
    show_properties,
    show_preferences,
    open_main_menu,
    // Menu only
    highlight_selection,
    redact_selection,
    link_selection,
    copy_annot,
    cut_annot,
    change_image,
    save_attachment,
    add_note,
    attach_file,
    manage_signatures,
    sign_with_certificate,
    /// The menu's signature, if the latest (menu only)
    remove_signature,
    sign_document,
    reply_annot,
    edit_annot,
    delete_annot,
    open_context_link,
    copy_context_link,
    copy_image,
    save_image,
    copy_table,
    save_table,
    copy_area,
    save_area,
    recognize_area,
    remove_recognized_area,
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
        /// `win.*` action name, for menus and shortcuts; only `none` has none
        name: ?[:0]const u8 = null,
        /// Shows a check mark, set with `menus.setToggle`
        toggle: bool = false,
        /// Needs a PDF
        pdf: bool = false,
        /// Still active while organizing pages
        organize: bool = false,
        /// Also runs on files from the start page, with no document open
        files: bool = false,
        /// From the start page, opens the PDF picked there first
        opens: bool = false,
        /// What this build or system may lack; without it the action isn't there at all
        needs: ?Feature = null,
    };

    pub const Feature = enum {
        /// Tesseract with a language installed
        ocr,
        /// Certificate signing, which builds may leave out
        signing,

        pub fn available(f: Feature) bool {
            return switch (f) {
                .ocr => recognize.available(),
                .signing => signing.available,
            };
        }

        pub fn builtIn(f: Feature) bool {
            return switch (f) {
                .ocr => recognize.compiledIn(),
                .signing => signing.available,
            };
        }
    };

    /// The action that `win.*` action `name` is, as menus name it
    pub fn named(comptime name: []const u8) Action {
        @setEvalBranchQuota(100_000);
        const bare = if (std.mem.startsWith(u8, name, "win.")) name["win.".len..] else name;
        for (std.enums.values(Action)) |a| {
            if (a.info().name) |n| if (std.mem.eql(u8, n, bare)) return a;
        }
        @compileError("no action named " ++ name);
    }

    /// Not missing what it needs
    pub fn available(a: Action) bool {
        const needs = a.info().needs orelse return true;
        return needs.available();
    }

    /// Compiled in without triggering runtime probes (e.g. Tesseract).
    pub fn builtIn(a: Action) bool {
        const needs = a.info().needs orelse return true;
        return needs.builtIn();
    }

    /// The tab `tab_1` to `tab_8` select, from 0
    pub fn tabIndex(self: Action) ?usize {
        const first = @backingInt(Action.tab_1);
        const at = @backingInt(self);
        return if (at >= first and at <= @backingInt(Action.tab_8)) at - first else null;
    }

    pub fn info(a: Action) Info {
        return switch (a) {
            .none => .{},
            .scroll_down => .{ .name = "scroll-down" },
            .scroll_up => .{ .name = "scroll-up" },
            .scroll_left => .{ .name = "scroll-left" },
            .scroll_right => .{ .name = "scroll-right" },
            .scroll_left_edge => .{ .name = "scroll-left-edge" },
            .scroll_right_edge => .{ .name = "scroll-right-edge" },
            .half_page_down => .{ .name = "half-page-down" },
            .half_page_up => .{ .name = "half-page-up" },
            .page_down => .{ .name = "page-down" },
            .page_up => .{ .name = "page-up" },
            .next_page => .{ .name = "next-page" },
            .step_next_page => .{ .name = "step-next-page" },
            .prev_page => .{ .name = "prev-page" },
            .first_page => .{ .name = "first-page" },
            .last_page => .{ .name = "last-page" },
            .next_chapter => .{ .name = "next-chapter" },
            .prev_chapter => .{ .name = "prev-chapter" },
            .follow_links => .{ .name = "follow-links" },
            .zoom_in => .{ .name = "zoom-in", .organize = true },
            .zoom_out => .{ .name = "zoom-out", .organize = true },
            .zoom_reset => .{ .name = "zoom-reset", .organize = true },
            .zoom_fit_width => .{ .name = "fit-width", .organize = true },
            .zoom_fit_page => .{ .name = "fit-page", .organize = true },
            .open_file => .{ .name = "open", .organize = true },
            .organize_pages => .{ .name = "organize-pages", .toggle = true, .pdf = true, .organize = true },
            .organize_at => .{ .name = "organize-at", .pdf = true, .organize = true },
            .page_rotate_cw => .{ .name = "page-rotate-cw", .pdf = true, .organize = true },
            .page_rotate_ccw => .{ .name = "page-rotate-ccw", .pdf = true, .organize = true },
            .page_delete => .{ .name = "page-delete", .pdf = true, .organize = true },
            .page_extract => .{ .name = "page-extract", .pdf = true, .organize = true },
            .page_insert_file => .{ .name = "page-insert-file", .pdf = true, .organize = true },
            .page_crop => .{ .name = "page-crop", .pdf = true, .organize = true },
            .page_numbering => .{ .name = "page-numbering", .pdf = true, .organize = true },
            .page_watermark => .{ .name = "page-watermark", .pdf = true, .organize = true },
            .page_bates_numbers => .{ .name = "page-bates-numbers", .pdf = true, .organize = true },
            .page_recognize_text => .{ .name = "page-recognize-text", .pdf = true, .organize = true, .needs = .ocr },
            .page_remove_recognized_text => .{ .name = "page-remove-recognized-text", .pdf = true, .organize = true },
            .crop_pages => .{ .name = "crop-pages", .pdf = true, .opens = true },
            .recognize_text => .{ .name = "recognize-text", .pdf = true, .opens = true, .needs = .ocr },
            .number_pages => .{ .name = "number-pages", .pdf = true, .opens = true },
            .remove_recognized_text => .{ .name = "remove-recognized-text", .pdf = true, .opens = true },
            .add_watermark => .{ .name = "add-watermark", .pdf = true, .files = true },
            .add_bates_numbers => .{ .name = "add-bates-numbers", .pdf = true, .files = true },
            .find_and_redact => .{ .name = "find-and-redact", .pdf = true },
            .save_file => .{ .name = "save", .organize = true },
            .save_file_as => .{ .name = "save-as", .organize = true },
            .export_form_data => .{ .name = "export-form-data", .pdf = true, .organize = true },
            .import_form_data => .{ .name = "import-form-data", .pdf = true, .organize = true },
            .merge_documents => .{ .name = "merge", .pdf = true, .organize = true, .files = true },
            .split_document => .{ .name = "split", .pdf = true, .organize = true, .files = true },
            .compare_documents => .{ .name = "compare", .pdf = true, .organize = true, .files = true },
            .next_change => .{ .name = "next-change", .pdf = true },
            .prev_change => .{ .name = "prev-change", .pdf = true },
            .review_change => .{ .name = "review-change", .pdf = true },
            .save_comparison_report => .{ .name = "save-comparison-report" },
            .compress_document => .{ .name = "compress", .pdf = true, .organize = true, .files = true },
            .flatten_document => .{ .name = "flatten", .pdf = true, .organize = true, .files = true },
            .n_up_document => .{ .name = "n-up", .pdf = true, .organize = true, .files = true },
            .cut_document => .{ .name = "cut-pages", .pdf = true, .organize = true, .files = true },
            .poster_document => .{ .name = "poster", .pdf = true, .organize = true, .files = true },
            .export_document => .{ .name = "export", .organize = true, .files = true },
            .repair_document => .{ .name = "repair", .pdf = true, .organize = true, .files = true },
            .protect_document => .{ .name = "protect", .pdf = true, .organize = true, .files = true },
            .unprotect_document => .{ .name = "remove-password", .pdf = true, .organize = true, .files = true },
            .print_document => .{ .name = "print", .organize = true },
            .toggle_annotate => .{ .name = "toggle-annotate", .pdf = true },
            .undo => .{ .name = "undo", .organize = true },
            .redo => .{ .name = "redo", .organize = true },
            .open_search => .{ .name = "search" },
            .open_search_backward => .{ .name = "search-backward" },
            .search_text => .{ .name = "search-text" },
            .search_next => .{ .name = "search-next" },
            .search_prev => .{ .name = "search-prev" },
            .copy_selection => .{ .name = "copy" },
            .cut => .{ .name = "cut", .pdf = true },
            .paste => .{ .name = "paste", .pdf = true },
            .paste_in_place => .{ .name = "paste-in-place", .pdf = true },
            .focus_page_entry => .{ .name = "focus-page-entry", .organize = true },
            .toggle_fullscreen => .{ .name = "fullscreen", .organize = true },
            .start_presentation => .{ .name = "present" },
            .toggle_chrome => .{ .name = "toggle-chrome", .organize = true },
            .toggle_sidebar => .{ .name = "toggle-sidebar", .organize = true },
            .focus_sidebar => .{ .name = "focus-sidebar" },
            .toggle_dark_mode => .{ .name = "dark-mode", .toggle = true, .organize = true },
            .toggle_link_highlights => .{ .name = "highlight-links", .toggle = true },
            .toggle_dual_page => .{ .name = "dual-page", .toggle = true },
            .toggle_continuous => .{ .name = "continuous", .toggle = true },
            .toggle_odd_left => .{ .name = "odd-left", .toggle = true },
            .toggle_rtl => .{ .name = "rtl", .toggle = true },
            .show_list => .{ .name = "show-list" },
            .show_grid => .{ .name = "show-grid" },
            .rotate_cw => .{ .name = "rotate-cw", .organize = true },
            .rotate_ccw => .{ .name = "rotate-ccw", .organize = true },
            .history_back => .{ .name = "history-back" },
            .history_forward => .{ .name = "history-forward" },
            .close_document => .{ .name = "close-document", .organize = true },
            .new_window => .{ .name = "new-window", .organize = true },
            .new_tab => .{ .name = "new-tab", .organize = true },
            .tab_overview => .{ .name = "tab-overview", .organize = true },
            .next_tab => .{ .name = "next-tab", .organize = true },
            .prev_tab => .{ .name = "prev-tab", .organize = true },
            .move_tab_left => .{ .name = "move-tab-left", .organize = true },
            .move_tab_right => .{ .name = "move-tab-right", .organize = true },
            .tab_1 => .{ .name = "tab-1", .organize = true },
            .tab_2 => .{ .name = "tab-2", .organize = true },
            .tab_3 => .{ .name = "tab-3", .organize = true },
            .tab_4 => .{ .name = "tab-4", .organize = true },
            .tab_5 => .{ .name = "tab-5", .organize = true },
            .tab_6 => .{ .name = "tab-6", .organize = true },
            .tab_7 => .{ .name = "tab-7", .organize = true },
            .tab_8 => .{ .name = "tab-8", .organize = true },
            .tab_last => .{ .name = "tab-last", .organize = true },
            .quit => .{ .name = "quit", .organize = true },
            .show_shortcuts => .{ .name = "shortcuts", .organize = true },
            .show_properties => .{ .name = "properties", .organize = true },
            .show_preferences => .{ .name = "preferences", .organize = true },
            .open_main_menu => .{ .name = "open-main-menu", .organize = true },
            .highlight_selection => .{ .name = "highlight-selection", .pdf = true },
            .redact_selection => .{ .name = "redact-selection", .pdf = true },
            .link_selection => .{ .name = "link-selection", .pdf = true },
            .copy_annot => .{ .name = "copy-annot", .pdf = true },
            .cut_annot => .{ .name = "cut-annot", .pdf = true },
            .change_image => .{ .name = "change-image", .pdf = true },
            .save_attachment => .{ .name = "save-attachment", .pdf = true },
            .add_note => .{ .name = "add-note", .pdf = true },
            .attach_file => .{ .name = "attach-file", .pdf = true },
            .manage_signatures => .{ .name = "manage-signatures" },
            .sign_with_certificate => .{ .name = "sign-with-certificate", .pdf = true, .needs = .signing },
            .remove_signature => .{ .name = "remove-signature", .pdf = true },
            .sign_document => .{ .name = "sign-document", .pdf = true, .files = true, .needs = .signing },
            .reply_annot => .{ .name = "reply-annot", .pdf = true },
            .edit_annot => .{ .name = "edit-annot", .pdf = true },
            .delete_annot => .{ .name = "delete-annot", .pdf = true },
            .open_context_link => .{ .name = "open-context-link" },
            .copy_context_link => .{ .name = "copy-context-link" },
            .copy_image => .{ .name = "copy-image" },
            .save_image => .{ .name = "save-image" },
            .copy_table => .{ .name = "copy-table" },
            .save_table => .{ .name = "save-table" },
            .copy_area => .{ .name = "copy-area" },
            .save_area => .{ .name = "save-area" },
            .recognize_area => .{ .name = "recognize-area", .pdf = true, .needs = .ocr },
            .remove_recognized_area => .{ .name = "remove-recognized-area", .pdf = true },
            .about => .{ .name = "about", .organize = true },
            .add_bookmark => .{ .name = "add-bookmark", .pdf = true },
            .add_bookmark_here => .{ .name = "add-bookmark-here", .pdf = true },
            .rename_bookmark => .{ .name = "rename-bookmark" },
            .move_bookmark_up => .{ .name = "move-bookmark-up" },
            .move_bookmark_down => .{ .name = "move-bookmark-down" },
            .indent_bookmark => .{ .name = "indent-bookmark" },
            .outdent_bookmark => .{ .name = "outdent-bookmark" },
            .delete_bookmark => .{ .name = "delete-bookmark" },
        };
    }
};

/// Bindings the shortcuts dialog doesn't list: alternate spellings, and keys shared by
/// several listed actions
const unlisted = [_]struct { []const u8, Action }{
    .{ "Down j", .scroll_down },
    .{ "Up k", .scroll_up },
    .{ "Left h", .scroll_left },
    .{ "Right l", .scroll_right },
    .{ "asciicircum", .scroll_left_edge },
    .{ "dollar", .scroll_right_edge },
    .{ "n", .next_page },
    .{ "<Shift>j", .step_next_page },
    .{ "<Alt>1", .tab_1 },
    .{ "<Alt>2", .tab_2 },
    .{ "<Alt>3", .tab_3 },
    .{ "<Alt>4", .tab_4 },
    .{ "<Alt>5", .tab_5 },
    .{ "<Alt>6", .tab_6 },
    .{ "<Alt>7", .tab_7 },
    .{ "<Alt>8", .tab_8 },
    .{ "<Alt>9", .tab_last },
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
};

/// As the shortcuts dialog lists them, marked for translation; those with an action are
/// bound
pub const shortcut_sections = [_]struct { [*:0]const u8, []const Shortcut }{
    .{ i18n.mark("Document"), &.{
        .{ .title = i18n.mark("Open"), .accel = "<Control>o", .action = .open_file },
        .{ .title = i18n.mark("Save"), .accel = "<Control>s", .action = .save_file },
        .{ .title = i18n.mark("Save As"), .accel = "<Control><Shift>s", .action = .save_file_as },
        .{ .title = i18n.mark("Print"), .accel = "<Control>p", .action = .print_document },
        .{ .title = i18n.mark("Properties"), .accel = "<Alt>Return", .action = .show_properties },
        .{ .title = i18n.mark("New Window"), .accel = "<Control>n", .action = .new_window },
        .{ .title = i18n.mark("New Tab"), .subtitle = i18n.mark("With the recent documents"), .accel = "<Control>t", .action = .new_tab },
        .{ .title = i18n.mark("Show All Tabs"), .accel = "<Control><Shift>o", .action = .tab_overview },
        .{ .title = i18n.mark("Close Document"), .subtitle = i18n.mark("The last one goes back to the recent documents"), .accel = "<Control>w", .action = .close_document },
        .{ .title = i18n.mark("Next Document"), .subtitle = i18n.mark("Or gt"), .accel = "<Control>Page_Down <Control>Tab", .action = .next_tab },
        .{ .title = i18n.mark("Previous Document"), .subtitle = i18n.mark("Or gT"), .accel = "<Control>Page_Up <Control><Shift>Tab <Control><Shift>ISO_Left_Tab", .action = .prev_tab },
        .{ .title = i18n.mark("Switch to Tab 1–9"), .subtitle = i18n.mark("Alt+1 through Alt+8, Alt+9 for last tab"), .accel = "<Alt>1 <Alt>9" },
        .{ .title = i18n.mark("Move Document Left"), .accel = "<Control><Shift>Page_Up", .action = .move_tab_left },
        .{ .title = i18n.mark("Move Document Right"), .accel = "<Control><Shift>Page_Down", .action = .move_tab_right },
        .{ .title = i18n.mark("Quit"), .accel = "<Control>q q", .action = .quit },
        .{ .title = i18n.mark("Main Menu"), .accel = "F10", .action = .open_main_menu },
        .{ .title = i18n.mark("Preferences"), .accel = "<Control>comma", .action = .show_preferences },
        .{ .title = i18n.mark("Keyboard Shortcuts"), .accel = "<Control>question", .action = .show_shortcuts },
    } },
    .{ i18n.mark("Navigation"), &.{
        .{ .title = i18n.mark("Scroll"), .accel = "Up Down Left Right", .subtitle = i18n.mark("Or h, j, k and l (prefix with a number to repeat)") },
        .{ .title = i18n.mark("Scroll to Left / Right Edge"), .accel = "asciicircum dollar" },
        .{ .title = i18n.mark("Half a Page Down"), .accel = "d", .action = .half_page_down },
        .{ .title = i18n.mark("Half a Page Up"), .accel = "u", .action = .half_page_up },
        .{ .title = i18n.mark("Screen Down"), .accel = "Page_Down space", .action = .page_down },
        .{ .title = i18n.mark("Screen Up"), .accel = "Page_Up <Shift>space b", .action = .page_up },
        .{ .title = i18n.mark("Next Page"), .accel = "<Shift>j n", .subtitle = i18n.mark("n steps search matches while searching") },
        .{ .title = i18n.mark("Previous Page"), .accel = "<Shift>k p", .action = .prev_page },
        .{ .title = i18n.mark("First Page"), .accel = "Home", .subtitle = i18n.mark("Or gg (number + gg or G goes to that page)"), .action = .first_page },
        .{ .title = i18n.mark("Last Page"), .accel = "End <Shift>g", .subtitle = i18n.mark("Number + % jumps to a percentage"), .action = .last_page },
        .{ .title = i18n.mark("Next Chapter"), .accel = "braceright", .action = .next_chapter },
        .{ .title = i18n.mark("Previous Chapter"), .accel = "braceleft", .action = .prev_chapter },
        .{ .title = i18n.mark("Go to Page"), .accel = "<Control>l colon", .action = .focus_page_entry },
        .{ .title = i18n.mark("Follow Link"), .accel = "f", .subtitle = i18n.mark("Type the hint letters shown on visible links"), .action = .follow_links },
        .{ .title = i18n.mark("Set / Jump to Mark"), .accel = "", .subtitle = i18n.mark("Press m then a–z to set, ' then a–z to jump, '' for last jump") },
        .{ .title = i18n.mark("Back"), .accel = "<Alt>Left bracketleft", .action = .history_back },
        .{ .title = i18n.mark("Forward"), .accel = "<Alt>Right bracketright", .action = .history_forward },
    } },
    .{ i18n.mark("Search"), &.{
        .{ .title = i18n.mark("Find"), .accel = "<Control>f slash", .subtitle = i18n.mark("Enter returns to the page keeping matches highlighted"), .action = .open_search },
        .{ .title = i18n.mark("Find Backward"), .accel = "question", .action = .open_search_backward },
        .{ .title = i18n.mark("Search Text in Recent Documents"), .accel = "<Control><Shift>f", .action = .search_text },
        .{ .title = i18n.mark("Next Match"), .accel = "<Control>g F3", .subtitle = i18n.mark("Or n while viewing the document"), .action = .search_next },
        .{ .title = i18n.mark("Previous Match"), .accel = "<Control><Shift>g <Shift>F3 <Shift>n", .action = .search_prev },
    } },
    .{ i18n.mark("Comparing Versions"), &.{
        .{ .title = i18n.mark("Next Change"), .accel = "<Alt>Down", .action = .next_change },
        .{ .title = i18n.mark("Previous Change"), .accel = "<Alt>Up", .action = .prev_change },
        .{ .title = i18n.mark("Mark Change Reviewed"), .accel = "<Alt>m", .subtitle = i18n.mark("And go to the next"), .action = .review_change },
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
        .{ .title = i18n.mark("Focus Sidebar"), .accel = "o", .subtitle = i18n.mark("Or go (outline), gp (pages), ga (annotations); Esc returns to page; H / L switch tabs"), .action = .focus_sidebar },
        .{ .title = i18n.mark("Add Bookmark"), .accel = "<Shift>b", .action = .add_bookmark },
        .{ .title = i18n.mark("Toggle Header Bar"), .accel = "<Control>h", .action = .toggle_chrome },
        .{ .title = i18n.mark("Fullscreen"), .accel = "F11", .action = .toggle_fullscreen },
        .{ .title = i18n.mark("Present"), .accel = "F5", .action = .start_presentation },
        .{ .title = i18n.mark("Show List"), .accel = "<Control>1", .subtitle = i18n.mark("In the library and recent documents"), .action = .show_list },
        .{ .title = i18n.mark("Show Covers"), .accel = "<Control>2", .subtitle = i18n.mark("In the library and recent documents"), .action = .show_grid },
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
        .{ .title = i18n.mark("Move or Resize Without Snapping"), .accel = "", .subtitle = i18n.mark("Hold Ctrl while dragging") },
        .{ .title = i18n.mark("Draw a Polygon"), .accel = "", .subtitle = i18n.mark("Click each corner, double-click to close") },
        .{ .title = i18n.mark("Edit Selected Text"), .accel = "Return" },
        .{ .title = i18n.mark("Delete Selected Annotation"), .accel = "Delete BackSpace" },
        .{ .title = i18n.mark("Finish Typing or Drawing"), .accel = "Escape <Control>Return" },
        .{ .title = i18n.mark("Bold"), .accel = "<Control>b", .subtitle = i18n.mark("While editing page text") },
        .{ .title = i18n.mark("Italic"), .accel = "<Control>i", .subtitle = i18n.mark("While editing page text") },
        .{ .title = i18n.mark("Underline"), .accel = "<Control>u", .subtitle = i18n.mark("While editing page text") },
        .{ .title = i18n.mark("Strikethrough"), .accel = "<Control><Shift>x", .subtitle = i18n.mark("While editing page text") },
    } },
    .{ i18n.mark("Organize Pages"), &.{
        .{ .title = i18n.mark("Organize Pages"), .accel = "<Control><Shift>p", .action = .organize_pages },
        .{ .title = i18n.mark("Select Pages"), .accel = "Up Down Left Right Home End", .subtitle = i18n.mark("Or h, j, k, l, g, G, d, u; Shift extends the selection") },
        .{ .title = i18n.mark("Select All Pages"), .accel = "<Control>a" },
        .{ .title = i18n.mark("Move Pages"), .accel = "<Alt>h <Alt>j <Alt>k <Alt>l", .subtitle = i18n.mark("Or Ctrl+Arrows, or drag them") },
        .{ .title = i18n.mark("Rotate Selected Pages"), .accel = "r <Shift>r" },
        .{ .title = i18n.mark("Delete Selected Pages"), .accel = "Delete BackSpace x" },
        .{ .title = i18n.mark("Thumbnail Size"), .accel = "<Control>plus <Control>minus <Control>0" },
        .{ .title = i18n.mark("Open Page"), .accel = "Return", .subtitle = i18n.mark("Or double-click it") },
        .{ .title = i18n.mark("Back to the Document"), .accel = "Escape" },
    } },
    .{ i18n.mark("Presentation"), &.{
        .{ .title = i18n.mark("Next Slide"), .accel = "Right Down Page_Down space Return n j" },
        .{ .title = i18n.mark("Previous Slide"), .accel = "Left Up Page_Up BackSpace p k h" },
        .{ .title = i18n.mark("First / Last Slide"), .accel = "Home End g <Shift>g" },
        .{ .title = i18n.mark("Go to Slide"), .accel = "", .subtitle = i18n.mark("Type a slide number and press Enter") },
        .{ .title = i18n.mark("Toggle Laser Pointer"), .accel = "l", .subtitle = i18n.mark("Drag left button to draw, right-click to erase") },
        .{ .title = i18n.mark("Undo Stroke"), .accel = "<Control>z" },
        .{ .title = i18n.mark("Clear Slide Drawings"), .accel = "c" },
        .{ .title = i18n.mark("Black Screen"), .accel = "b period" },
        .{ .title = i18n.mark("White Screen"), .accel = "w comma" },
        .{ .title = i18n.mark("Dark Reading Mode"), .accel = "i" },
        .{ .title = i18n.mark("Slide Overview"), .accel = "Tab" },
        .{ .title = i18n.mark("Speaker Notes View"), .accel = "s" },
        .{ .title = i18n.mark("Swap Screens"), .accel = "x" },
        .{ .title = i18n.mark("Pause / Reset Timer"), .accel = "t r" },
        .{ .title = i18n.mark("Exit Presentation"), .accel = "Escape F5 q" },
    } },
};

/// Where a key works
pub const Scope = enum {
    /// Anywhere in the window, before the focused widget sees it: with Ctrl or Alt, or a
    /// function key. Menus show these by themselves
    app,
    /// Unless the focused widget takes it, as a text entry takes Ctrl+C
    editing,
    /// While the page view or the page grid has focus, as typing goes elsewhere
    view,
};

fn scopeOf(comptime accel: []const u8) Scope {
    const ctrl = std.mem.find(u8, accel, "<Control>") != null;
    const alt = std.mem.find(u8, accel, "<Alt>") != null;
    const key = accel[if (std.mem.findScalarLast(u8, accel, '>')) |i| i + 1 else 0..];
    // Ctrl+B also makes text bold where it is edited
    if (ctrl and !alt and key.len == 1 and std.mem.findScalar(u8, "abcvxyz", key[0]) != null) return .editing;
    const function_key = key.len >= 2 and key[0] == 'F' and std.ascii.isDigit(key[1]);
    return if (ctrl or alt or function_key) .app else .view;
}

pub const Binding = struct { accel: [:0]const u8, action: Action, scope: Scope };

/// Every key bound to an action
pub const bindings: []const Binding = blk: {
    @setEvalBranchQuota(200_000);
    var list: []const Binding = &.{};
    for (shortcut_sections) |sec| for (sec[1]) |sc| if (sc.action != .none) {
        list = list ++ split(sc.accel, sc.action);
    };
    for (unlisted) |u| list = list ++ split(u[0], u[1]);
    const out = list[0..list.len].*;
    break :blk &out;
};

fn split(comptime accels: []const u8, comptime action: Action) []const Binding {
    var list: []const Binding = &.{};
    var it = std.mem.tokenizeScalar(u8, accels, ' ');
    while (it.next()) |accel| list = list ++ .{Binding{ .accel = accel ++ "", .action = action, .scope = scopeOf(accel) }};
    return list;
}

/// Menus show the first, unless GTK shows it
pub fn shownAccel(comptime action: Action) ?[:0]const u8 {
    for (bindings) |b| if (b.action == action) return if (b.scope == .app) null else b.accel;
    return null;
}

test "keymap scopes" {
    try std.testing.expectEqual(Scope.app, scopeOf("<Control>o"));
    try std.testing.expectEqual(Scope.app, scopeOf("<Alt>Left"));
    try std.testing.expectEqual(Scope.app, scopeOf("F11"));
    try std.testing.expectEqual(Scope.app, scopeOf("<Shift>F3"));
    try std.testing.expectEqual(Scope.app, scopeOf("<Control><Shift>f"));
    try std.testing.expectEqual(Scope.editing, scopeOf("<Control>c"));
    try std.testing.expectEqual(Scope.editing, scopeOf("<Control><Shift>z"));
    try std.testing.expectEqual(Scope.editing, scopeOf("<Control><Shift>v"));
    try std.testing.expectEqual(Scope.editing, scopeOf("<Control>b"));
    try std.testing.expectEqual(Scope.view, scopeOf("f"));
    try std.testing.expectEqual(Scope.view, scopeOf("<Shift>g"));
    try std.testing.expectEqual(Scope.view, scopeOf("Page_Down"));
    try std.testing.expectEqual(Scope.view, scopeOf("<Shift>space"));
}

test "keymap binds each key once, and names each action" {
    for (bindings, 0..) |a, i| {
        for (bindings[i + 1 ..]) |b| if (std.mem.eql(u8, a.accel, b.accel)) {
            std.debug.print("{s} is bound twice\n", .{a.accel});
            return error.TestUnexpectedResult;
        };
    }
    for (std.enums.values(Action)) |a| try std.testing.expect((a.info().name == null) == (a == .none));
}

test "keymap shows in menus only what GTK doesn't" {
    try std.testing.expectEqual(null, shownAccel(.open_file));
    try std.testing.expectEqualStrings("<Control>c", shownAccel(.copy_selection).?);
    try std.testing.expectEqualStrings("c", shownAccel(.toggle_continuous).?);
}
