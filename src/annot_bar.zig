//! The annotation toolbar floating over the page, which slides out of its Annotate button: tools, colour, font, stroke width, undo, redo, save.

const std = @import("std");
const c = @import("c");
const ui = @import("gtk_util.zig");

pub const Tool = enum(u8) { select, highlight, freetext, ink };

/// The PDF standard fonts MuPDF draws text annotations with, in the font menu's order
pub const font_families = [_][*:0]const u8{ "Sans", "Serif", "Mono" };

pub const Event = union(enum) {
    tool: Tool,
    color: [3]f32,
    /// `family` indexes `font_families`
    font: struct { family: usize, size: f32 },
    stroke_width: f32,
    undo,
    redo,
    save,
};

pub const AnnotBar = struct {
    /// The pill holding the tools and the Annotate button
    root: *c.GtkWidget,
    revealer: *c.GtkWidget,
    /// Shows and hides the tools; the window listens to it
    toggle: *c.GtkToggleButton,
    tools: *c.AdwToggleGroup,
    color_btn: *c.GtkWidget,
    font_box: *c.GtkWidget,
    font_family: *c.GtkDropDown,
    font_size: *c.GtkSpinButton,
    width_box: *c.GtkWidget,
    width_spin: *c.GtkSpinButton,
    undo_btn: *c.GtkWidget,
    redo_btn: *c.GtkWidget,
    save_btn: *c.GtkWidget,
    /// Set while the setters below change the widgets, so they don't report back
    updating: bool = false,
    on_event: *const fn (?*anyopaque, Event) void,
    userdata: ?*anyopaque,

    const tool_specs = [_]struct { [*:0]const u8, [*:0]const u8, [*:0]const u8 }{
        .{ "pointer-symbolic", "select", "Select — select text or annotations, and follow links; arrows move an annotation (Shift: faster, Ctrl or Alt: by a pixel), double-click text to edit it" },
        .{ "marker-symbolic", "highlight", "Highlight — drag over text to highlight" },
        .{ "insert-text-symbolic", "text", "Text — click to type on the page, or on text to edit it; Esc or click elsewhere to finish" },
        .{ "document-edit-symbolic", "draw", "Draw — freehand draw or sign (nearby strokes auto-group)" },
    };

    pub fn create(on_event: *const fn (?*anyopaque, Event) void, userdata: ?*anyopaque) !*AnnotBar {
        const self = try std.heap.c_allocator.create(AnnotBar);

        const revealer = c.gtk_revealer_new();
        c.gtk_revealer_set_transition_type(ui.cast(*c.GtkRevealer, revealer), c.GTK_REVEALER_TRANSITION_TYPE_SLIDE_LEFT);

        const box_w = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
        const box = ui.cast(*c.GtkBox, box_w);
        c.gtk_widget_add_css_class(box_w, "toolbar");

        const tools = ui.cast(*c.AdwToggleGroup, c.adw_toggle_group_new());
        for (tool_specs) |spec| {
            const t = c.adw_toggle_new();
            c.adw_toggle_set_icon_name(t, spec[0]);
            c.adw_toggle_set_name(t, spec[1]);
            c.adw_toggle_set_tooltip(t, spec[2]);
            c.adw_toggle_group_add(tools, t);
        }
        c.adw_toggle_group_set_active(tools, 0);
        c.gtk_box_append(box, ui.cast(*c.GtkWidget, tools));

        const cdlg = c.gtk_color_dialog_new();
        c.gtk_color_dialog_set_with_alpha(cdlg, 0);
        const color_btn = c.gtk_color_dialog_button_new(cdlg);
        c.gtk_widget_set_tooltip_text(color_btn, "Annotation Color");
        const init_col: c.GdkRGBA = .{ .red = 1.0, .green = 0.92, .blue = 0.25, .alpha = 1.0 };
        c.gtk_color_dialog_button_set_rgba(ui.cast(*c.GtkColorDialogButton, color_btn), &init_col);
        c.gtk_box_append(box, color_btn);

        const font_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
        const family_names = font_families ++ [_]?[*:0]const u8{null};
        const font_family = c.gtk_drop_down_new_from_strings(@ptrCast(&family_names));
        c.gtk_widget_set_tooltip_text(font_family, "Font");
        c.gtk_box_append(ui.cast(*c.GtkBox, font_box), font_family);
        const font_size = c.gtk_spin_button_new_with_range(6.0, 300.0, 1.0);
        c.gtk_spin_button_set_value(ui.cast(*c.GtkSpinButton, font_size), 12.0);
        c.gtk_widget_set_tooltip_text(font_size, "Font Size (pt)");
        c.gtk_box_append(ui.cast(*c.GtkBox, font_box), font_size);
        c.gtk_box_append(box, font_box);

        const width_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
        const width_spin = c.gtk_spin_button_new_with_range(0.5, 12.0, 0.5);
        c.gtk_spin_button_set_value(ui.cast(*c.GtkSpinButton, width_spin), 2.0);
        c.gtk_spin_button_set_digits(ui.cast(*c.GtkSpinButton, width_spin), 1);
        c.gtk_widget_set_tooltip_text(width_spin, "Stroke Width (pt)");
        c.gtk_box_append(ui.cast(*c.GtkBox, width_box), width_spin);
        c.gtk_box_append(box, width_box);

        c.gtk_box_append(box, c.gtk_separator_new(c.GTK_ORIENTATION_VERTICAL));

        const undo_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
        c.gtk_widget_add_css_class(undo_box, "linked");
        const undo_btn = iconButton("edit-undo-symbolic", "Undo (Ctrl+Z)");
        const redo_btn = iconButton("edit-redo-symbolic", "Redo (Ctrl+Shift+Z)");
        c.gtk_box_append(ui.cast(*c.GtkBox, undo_box), undo_btn);
        c.gtk_box_append(ui.cast(*c.GtkBox, undo_box), redo_btn);
        c.gtk_box_append(box, undo_box);

        const save_btn = iconButton("document-save-symbolic", "Save PDF (Ctrl+S)");
        c.gtk_box_append(box, save_btn);

        // Scrolls sideways when the window is narrower than the toolbar
        const scroller = c.gtk_scrolled_window_new();
        const sw = ui.cast(*c.GtkScrolledWindow, scroller);
        c.gtk_scrolled_window_set_policy(sw, c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_NEVER);
        c.gtk_scrolled_window_set_propagate_natural_width(sw, 1);
        c.gtk_scrolled_window_set_propagate_natural_height(sw, 1);
        c.gtk_scrolled_window_set_child(sw, box_w);
        c.gtk_revealer_set_child(ui.cast(*c.GtkRevealer, revealer), scroller);

        const toggle = c.gtk_toggle_button_new();
        c.gtk_widget_add_css_class(toggle, "circular");
        c.gtk_widget_add_css_class(toggle, "flat");
        c.gtk_widget_set_valign(toggle, c.GTK_ALIGN_CENTER);

        // A round button alone, a pill once the tools slide out to its left
        const root = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
        c.gtk_widget_add_css_class(root, "tpz-floating");
        c.gtk_widget_add_css_class(root, "tpz-pill");
        c.gtk_widget_set_overflow(root, c.GTK_OVERFLOW_HIDDEN);
        c.gtk_widget_set_halign(root, c.GTK_ALIGN_END);
        c.gtk_box_append(ui.cast(*c.GtkBox, root), revealer);
        c.gtk_box_append(ui.cast(*c.GtkBox, root), toggle);

        self.* = .{
            .root = root,
            .revealer = revealer,
            .toggle = ui.cast(*c.GtkToggleButton, toggle),
            .tools = tools,
            .color_btn = color_btn,
            .font_box = font_box,
            .font_family = ui.cast(*c.GtkDropDown, font_family),
            .font_size = ui.cast(*c.GtkSpinButton, font_size),
            .width_box = width_box,
            .width_spin = ui.cast(*c.GtkSpinButton, width_spin),
            .undo_btn = undo_btn,
            .redo_btn = redo_btn,
            .save_btn = save_btn,
            .on_event = on_event,
            .userdata = userdata,
        };
        self.showOptions(.select);
        self.setRevealed(false);

        ui.connect(tools, "notify::active", &onToolNotify, self);
        ui.connect(color_btn, "notify::rgba", &onColorNotify, self);
        ui.connect(font_family, "notify::selected", &onFontNotify, self);
        ui.connect(font_size, "value-changed", &onFontSizeChanged, self);
        ui.connect(width_spin, "value-changed", &onStrokeWidthChanged, self);
        ui.connect(undo_btn, "clicked", &buttonHandler(.undo), self);
        ui.connect(redo_btn, "clicked", &buttonHandler(.redo), self);
        ui.connect(save_btn, "clicked", &buttonHandler(.save), self);
        return self;
    }

    pub fn destroy(self: *AnnotBar) void {
        std.heap.c_allocator.destroy(self);
    }

    fn iconButton(icon: [*:0]const u8, tip: [*:0]const u8) *c.GtkWidget {
        const btn = c.gtk_button_new_from_icon_name(icon);
        c.gtk_widget_set_tooltip_text(btn, tip);
        c.gtk_widget_set_sensitive(btn, 0);
        return btn;
    }

    pub fn widget(self: *const AnnotBar) *c.GtkWidget {
        return self.root;
    }

    pub fn setRevealed(self: *AnnotBar, revealed: bool) void {
        c.gtk_revealer_set_reveal_child(ui.cast(*c.GtkRevealer, self.revealer), @intFromBool(revealed));
        const btn = ui.cast(*c.GtkWidget, self.toggle);
        c.gtk_button_set_icon_name(ui.cast(*c.GtkButton, btn), if (revealed) "window-close-symbolic" else "document-edit-symbolic");
        c.gtk_widget_set_tooltip_text(btn, if (revealed) "Stop Annotating (e)" else "Annotate PDF (e)");
    }

    pub fn setTool(self: *AnnotBar, tool: Tool) void {
        self.updating = true;
        defer self.updating = false;
        c.adw_toggle_group_set_active(self.tools, @backingInt(tool));
        self.showOptions(tool);
    }

    /// Show the options for `kind` without changing the tool, e.g. for a selected annotation.
    /// Like the other setters, this doesn't report back.
    pub fn showOptions(self: *AnnotBar, kind: Tool) void {
        c.gtk_widget_set_visible(self.color_btn, @intFromBool(kind != .select));
        c.gtk_widget_set_visible(self.font_box, @intFromBool(kind == .freetext));
        c.gtk_widget_set_visible(self.width_box, @intFromBool(kind == .ink));
    }

    pub fn setColor(self: *AnnotBar, rgb: [3]f32) void {
        self.updating = true;
        defer self.updating = false;
        const rgba: c.GdkRGBA = .{ .red = rgb[0], .green = rgb[1], .blue = rgb[2], .alpha = 1.0 };
        c.gtk_color_dialog_button_set_rgba(ui.cast(*c.GtkColorDialogButton, self.color_btn), &rgba);
    }

    pub fn setFont(self: *AnnotBar, family: usize, size_pt: f32) void {
        self.updating = true;
        defer self.updating = false;
        c.gtk_drop_down_set_selected(self.font_family, @intCast(if (family < font_families.len) family else 0));
        c.gtk_spin_button_set_value(self.font_size, size_pt);
        updateFontSizeStep(self.font_size);
    }

    pub fn setStrokeWidth(self: *AnnotBar, width_pt: f32) void {
        self.updating = true;
        defer self.updating = false;
        c.gtk_spin_button_set_value(self.width_spin, width_pt);
    }

    pub fn setDirty(self: *AnnotBar, dirty: bool) void {
        c.gtk_widget_set_sensitive(self.save_btn, @intFromBool(dirty));
        if (dirty) {
            c.gtk_widget_add_css_class(self.save_btn, "suggested-action");
        } else {
            c.gtk_widget_remove_css_class(self.save_btn, "suggested-action");
        }
    }

    pub fn setUndoRedo(self: *AnnotBar, can_undo: bool, can_redo: bool) void {
        c.gtk_widget_set_sensitive(self.undo_btn, @intFromBool(can_undo));
        c.gtk_widget_set_sensitive(self.redo_btn, @intFromBool(can_redo));
    }

    fn emit(self: *AnnotBar, event: Event) void {
        if (!self.updating) self.on_event(self.userdata, event);
    }

    fn emitFont(self: *AnnotBar) void {
        self.emit(.{ .font = .{
            .family = c.gtk_drop_down_get_selected(self.font_family),
            .size = @floatCast(c.gtk_spin_button_get_value(self.font_size)),
        } });
    }

    /// Bigger steps at bigger sizes, so large text is a few clicks away
    fn updateFontSizeStep(spin: *c.GtkSpinButton) void {
        const v = c.gtk_spin_button_get_value(spin);
        const step: f64 = if (v < 24.0) 1.0 else if (v < 48.0) 2.0 else if (v < 96.0) 4.0 else 12.0;
        c.gtk_spin_button_set_increments(spin, step, step * 5.0);
    }

    fn onToolNotify(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self = ui.cast(*AnnotBar, data.?);
        if (self.updating) return;
        const tool = std.enums.fromInt(Tool, c.adw_toggle_group_get_active(group)) orelse .select;
        self.showOptions(tool);
        self.emit(.{ .tool = tool });
    }

    fn onColorNotify(btn: *c.GtkColorDialogButton, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
        const rgba = c.gtk_color_dialog_button_get_rgba(btn) orelse return;
        ui.cast(*AnnotBar, data.?).emit(.{ .color = .{ rgba.*.red, rgba.*.green, rgba.*.blue } });
    }

    fn onFontNotify(_: *c.GtkDropDown, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
        ui.cast(*AnnotBar, data.?).emitFont();
    }

    fn onFontSizeChanged(spin: *c.GtkSpinButton, data: ?*anyopaque) callconv(.c) void {
        updateFontSizeStep(spin);
        ui.cast(*AnnotBar, data.?).emitFont();
    }

    fn onStrokeWidthChanged(spin: *c.GtkSpinButton, data: ?*anyopaque) callconv(.c) void {
        ui.cast(*AnnotBar, data.?).emit(.{ .stroke_width = @floatCast(c.gtk_spin_button_get_value(spin)) });
    }

    fn buttonHandler(comptime event: Event) fn (*c.GtkButton, ?*anyopaque) callconv(.c) void {
        return struct {
            fn cb(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
                ui.cast(*AnnotBar, data.?).on_event(ui.cast(*AnnotBar, data.?).userdata, event);
            }
        }.cb;
    }
};
