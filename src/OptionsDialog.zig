//! View > Options (LiteIDE's OptionsBrowser): pages on the left, the
//! selected page's options on the right, and OK, Cancel and Apply. The
//! dialog works on a copy; OK and Apply hand it to the owner.
//!
//! Keys: Tab and Shift+Tab move between the page list, the options and the
//! buttons; arrows move within them. Space or Enter toggles a check box or
//! picks a color scheme, Enter edits a number or a command's keys (Enter
//! keeps the text, Escape drops it). Escape closes the dialog as Cancel
//! does.

const std = @import("std");
const vaxis = @import("vaxis");
const Theme = @import("theme.zig").Theme;
const LineEdit = @import("LineEdit.zig");
const Keymap = @import("Keymap.zig");
const Settings = @import("Settings.zig");
const Clipboard = @import("Clipboard.zig");
const text_layout = @import("text_layout.zig");
const mouse = @import("mouse.zig");
const Key = vaxis.Key;
const Allocator = std.mem.Allocator;

const OptionsDialog = @This();

pub const Values = struct {
    editor: Settings.EditorOptions,
    general: Settings.General,
    output: Settings.Output,
    language_servers: Settings.LanguageServers,
    /// One of `scheme_ids`, or the owner's string until another is picked.
    color_scheme: []const u8,
    keymap: Keymap,
};

pub const Page = enum {
    general,
    editor,
    color_style,
    build,
    language_servers,
    keyboard,

    fn title(page: Page) []const u8 {
        return switch (page) {
            .general => "General",
            .editor => "Editor",
            .color_style => "Color Style",
            .build => "Build",
            .language_servers => "Language Servers",
            .keyboard => "Keyboard",
        };
    }
};

const Region = enum { pages, content, buttons };

const Button = enum {
    reset,
    reset_all,
    edit,
    ok,
    cancel,
    apply,

    fn label(button: Button) []const u8 {
        return switch (button) {
            .reset => "Reset",
            .reset_all => "Reset All",
            .edit => "Edit",
            .ok => "OK",
            .cancel => "Cancel",
            .apply => "Apply",
        };
    }
};

const Row = union(enum) {
    header: []const u8,
    /// Not selectable.
    note: []const u8,
    /// An index into `scheme_ids`.
    scheme: usize,
    check: struct { label: []const u8, value: *bool },
    number: struct { label: []const u8, value: *u8 },
};

pub const Result = union(enum) {
    none,
    close,
    /// Apply, or OK when `close` is set.
    apply: struct { close: bool },
    /// Edit on the Color Style page: OK, then the scheme's file opens.
    edit_scheme,
};

allocator: Allocator,
visible: bool = false,
values: Values = undefined,
page: Page = .general,
region: Region = .pages,
row: usize = 0,
top: usize = 0,
button: Button = .ok,
/// The number or keys being edited.
editing: bool = false,
input: LineEdit,
/// An error or a warning about the last edit.
message: std.ArrayList(u8) = .empty,
message_is_error: bool = false,
page_height: usize = 10,
/// The color schemes to pick from; owned.
scheme_ids: [][]u8 = &.{},
/// Why schemes do not apply in this terminal, if they do not.
scheme_note: ?[]const u8 = null,
/// False after the wheel scrolled the selected row out of view.
follow_row: bool = true,
/// Where the parts were drawn last, and what the left button went down on.
pages_rect: mouse.Rect = .{},
rows_rect: mouse.Rect = .{},
button_hits: mouse.Hits(Button, 8) = .{},
pressed: ?Pressed = null,

const Pressed = union(enum) { input, row: usize, button: Button };

pub fn init(allocator: Allocator) OptionsDialog {
    return .{ .allocator = allocator, .input = .init(allocator) };
}

pub fn deinit(self: *OptionsDialog) void {
    self.input.deinit();
    self.message.deinit(self.allocator);
    self.freeSchemes();
}

fn freeSchemes(self: *OptionsDialog) void {
    for (self.scheme_ids) |id| self.allocator.free(id);
    self.allocator.free(self.scheme_ids);
    self.scheme_ids = &.{};
}

/// Takes the list of color schemes (allocated with the dialog's
/// allocator).
pub fn setSchemes(self: *OptionsDialog, ids: [][]u8, note: ?[]const u8) void {
    self.freeSchemes();
    self.scheme_ids = ids;
    self.scheme_note = note;
}

pub fn setClipboard(self: *OptionsDialog, clipboard: *Clipboard) void {
    self.input.clipboard = clipboard;
}

pub fn show(self: *OptionsDialog, values: Values) void {
    self.values = values;
    self.visible = true;
    self.region = .pages;
    self.row = self.firstRow();
    self.top = 0;
    self.editing = false;
    self.message.clearRetainingCapacity();
}

pub fn hide(self: *OptionsDialog) void {
    self.visible = false;
    self.editing = false;
}

// The rows of the option pages point into `values`, so they are built
// when needed rather than stored.

fn editorRows(self: *OptionsDialog, out: *std.ArrayList(Row)) !void {
    const editor = &self.values.editor;
    try out.appendSlice(self.allocator, &.{
        .{ .header = "Syntax Auto-completion" },
        .{ .check = .{ .label = "{ }", .value = &editor.auto_braces.brace } },
        .{ .check = .{ .label = "( )", .value = &editor.auto_braces.paren } },
        .{ .check = .{ .label = "[ ]", .value = &editor.auto_braces.bracket } },
        .{ .check = .{ .label = "' '", .value = &editor.auto_braces.single_quote } },
        .{ .check = .{ .label = "\" \"", .value = &editor.auto_braces.double_quote } },
        .{ .header = "Behavior" },
        .{ .check = .{ .label = "Automatic indentation", .value = &editor.auto_indent } },
        .{ .check = .{ .label = "Fuzzy code completion", .value = &editor.completion_fuzzy } },
        .{ .check = .{ .label = "Case sensitive code completion", .value = &editor.completion_case_sensitive } },
        .{ .number = .{ .label = "Code completion prefix length:", .value = &editor.completion_prefix_length } },
        .{ .header = "Display" },
        .{ .check = .{ .label = "Display line numbers", .value = &editor.line_numbers } },
    });
}

fn rows(self: *OptionsDialog, out: *std.ArrayList(Row)) !void {
    switch (self.page) {
        .general => try out.appendSlice(self.allocator, &.{
            .{ .header = "Monitoring files for modifications" },
            .{ .check = .{ .label = "Auto reload or close unmodified files changed on the drive", .value = &self.values.general.auto_reload } },
            .{ .header = "Folder View" },
            .{ .check = .{ .label = "File type icons (needs a Nerd Font)", .value = &self.values.general.file_icons } },
        }),
        .editor => try self.editorRows(out),
        .build => try out.appendSlice(self.allocator, &.{
            .{ .header = "Build Output" },
            .{ .check = .{ .label = "Clear the output before each command", .value = &self.values.output.auto_clear } },
        }),
        .color_style => {
            try out.append(self.allocator, .{ .header = "Color Style" });
            if (self.scheme_note) |note| try out.append(self.allocator, .{ .note = note });
            for (0..self.scheme_ids.len) |i| try out.append(self.allocator, .{ .scheme = i });
        },
        .language_servers => try out.appendSlice(self.allocator, &.{
            .{ .header = "Language Servers" },
            .{ .check = .{ .label = "Show diagnostics from language servers", .value = &self.values.language_servers.show_diagnostics } },
        }),
        .keyboard => {},
    }
}

fn rowCount(self: *OptionsDialog) usize {
    if (self.page == .keyboard) return std.enums.values(Keymap.Command).len;
    var list: std.ArrayList(Row) = .empty;
    defer list.deinit(self.allocator);
    self.rows(&list) catch return 0;
    return list.items.len;
}

fn selectable(self: *OptionsDialog, index: usize) bool {
    if (self.page == .keyboard) return true;
    var list: std.ArrayList(Row) = .empty;
    defer list.deinit(self.allocator);
    self.rows(&list) catch return false;
    if (index >= list.items.len) return false;
    return switch (list.items[index]) {
        .header, .note => false,
        else => true,
    };
}

fn firstRow(self: *OptionsDialog) usize {
    const count = self.rowCount();
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (self.selectable(i)) return i;
    }
    return 0;
}

fn moveRow(self: *OptionsDialog, step: isize, count_steps: usize) void {
    const count = self.rowCount();
    if (count == 0) return;
    var row = self.row;
    var moved: usize = 0;
    while (moved < count_steps) {
        const next: isize = @as(isize, @intCast(row)) + step;
        if (next < 0 or next >= count) break;
        row = @intCast(next);
        if (self.selectable(row)) {
            self.row = row;
            moved += 1;
        }
    }
}

fn buttons(self: OptionsDialog) []const Button {
    return switch (self.page) {
        .keyboard => &.{ .reset, .reset_all, .ok, .cancel, .apply },
        .color_style => &.{ .edit, .ok, .cancel, .apply },
        else => &.{ .ok, .cancel, .apply },
    };
}

fn setMessage(self: *OptionsDialog, is_error: bool, comptime format: []const u8, args: anytype) void {
    self.message.clearRetainingCapacity();
    self.message.print(self.allocator, format, args) catch {};
    self.message_is_error = is_error;
}

pub fn handleKey(self: *OptionsDialog, key: Key) !Result {
    self.follow_row = true;
    if (self.editing) return self.editKey(key);
    if (key.matches(Key.escape, .{})) return .close;
    if (key.matches(Key.tab, .{})) {
        self.region = switch (self.region) {
            .pages => .content,
            .content => .buttons,
            .buttons => .pages,
        };
        if (self.region == .buttons) self.button = .ok;
        return .none;
    }
    if (key.matches(Key.tab, .{ .shift = true })) {
        self.region = switch (self.region) {
            .pages => .buttons,
            .content => .pages,
            .buttons => .content,
        };
        if (self.region == .buttons) self.button = .ok;
        return .none;
    }
    switch (self.region) {
        .pages => {
            const pages = std.enums.values(Page);
            const index = @backingInt(self.page);
            if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{}) and index > 0) {
                self.switchPage(pages[index - 1]);
            } else if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{}) and index + 1 < pages.len) {
                self.switchPage(pages[index + 1]);
            } else if (key.matchesAny(&.{ Key.enter, Key.kp_enter, Key.right, Key.kp_right }, .{})) {
                self.region = .content;
            }
        },
        .content => return self.contentKey(key),
        .buttons => {
            const list = self.buttons();
            const index = std.mem.indexOfScalar(Button, list, self.button) orelse 0;
            if (key.matchesAny(&.{ Key.left, Key.kp_left }, .{}) and index > 0) {
                self.button = list[index - 1];
            } else if (key.matchesAny(&.{ Key.right, Key.kp_right }, .{}) and index + 1 < list.len) {
                self.button = list[index + 1];
            } else if (key.matchesAny(&.{ Key.enter, Key.kp_enter, Key.space }, .{})) {
                return self.press(self.button);
            }
        },
    }
    return .none;
}

/// The dialog is modal: events outside it do nothing. A click on a check
/// box or a color scheme changes it, on a number starts editing it, a
/// double click on a command edits its keys, and the buttons are clicked
/// on release, as QPushButton is.
pub fn handleMouse(self: *OptionsDialog, e: mouse.Event) !Result {
    if (e.isWheel()) {
        if (!e.in(self.rows_rect)) return .none;
        const lines = e.wheelLines();
        const target = @as(isize, @intCast(self.top)) + lines;
        self.top = @min(self.rowCount() -| self.rows_rect.height, @as(usize, @intCast(@max(0, target))));
        self.follow_row = false;
        return .none;
    }
    switch (e.kind) {
        .press => {
            self.pressed = null;
            if (e.button != .left) return .none;
            if (self.editing) {
                if (self.input.mousePress(e)) {
                    self.pressed = .input;
                    return .none;
                }
                // Leaving the field keeps its text, as a focus change
                // commits a QSpinBox or the shortcut editor.
                try self.finishEdit();
                if (self.editing) return .none;
            }
            if (e.in(self.pages_rect)) {
                const index: usize = @intCast(e.y(self.pages_rect));
                const pages = std.enums.values(Page);
                if (index < pages.len) {
                    if (pages[index] != self.page) self.switchPage(pages[index]);
                    self.region = .pages;
                }
                return .none;
            }
            if (self.rowAt(e)) |index| {
                self.region = .content;
                self.row = index;
                self.follow_row = true;
                self.pressed = .{ .row = index };
                if (self.page == .keyboard and e.clicks == 2) try self.activate(false);
                return .none;
            }
            if (self.button_hits.at(e)) |button| {
                self.region = .buttons;
                self.button = button;
                self.pressed = .{ .button = button };
            }
        },
        .drag => if (self.pressed) |pressed| switch (pressed) {
            .input => self.input.mouseDrag(e),
            .row => if (self.rowAt(e)) |index| {
                self.row = index;
                self.pressed = .{ .row = index };
            },
            .button => {},
        },
        .release => {
            const pressed = self.pressed orelse return .none;
            self.pressed = null;
            switch (pressed) {
                .input => {},
                .row => |index| if (self.page != .keyboard and self.rowAt(e) == index) try self.activate(false),
                .button => |button| if (self.button_hits.at(e) == button) return self.press(button),
            }
        },
        .motion => {},
    }
    return .none;
}

/// The selectable row under the event.
fn rowAt(self: *OptionsDialog, e: mouse.Event) ?usize {
    if (!e.in(self.rows_rect)) return null;
    const index = self.top + @as(usize, @intCast(e.y(self.rows_rect)));
    return if (self.selectable(index)) index else null;
}

fn switchPage(self: *OptionsDialog, page: Page) void {
    self.page = page;
    self.row = self.firstRow();
    self.top = 0;
    self.message.clearRetainingCapacity();
    if (std.mem.indexOfScalar(Button, self.buttons(), self.button) == null) self.button = .ok;
}

fn press(self: *OptionsDialog, button: Button) !Result {
    switch (button) {
        .ok => return .{ .apply = .{ .close = true } },
        // LiteEditorOption::editStyleFile, for the scheme picked.
        .edit => return .edit_scheme,
        .apply => return .{ .apply = .{ .close = false } },
        .cancel => return .close,
        // LiteAppOption::resetShortcuts and resetAllShortcuts.
        .reset => {
            const command = std.enums.values(Keymap.Command)[self.row];
            self.values.keymap.bindings.set(command, Keymap.defaultBindings(command));
            self.message.clearRetainingCapacity();
        },
        .reset_all => {
            self.values.keymap = .default;
            self.message.clearRetainingCapacity();
        },
    }
    return .none;
}

fn contentKey(self: *OptionsDialog, key: Key) !Result {
    if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{})) {
        self.moveRow(-1, 1);
    } else if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{})) {
        self.moveRow(1, 1);
    } else if (key.matchesAny(&.{ Key.page_up, Key.kp_page_up }, .{})) {
        self.moveRow(-1, self.page_height);
    } else if (key.matchesAny(&.{ Key.page_down, Key.kp_page_down }, .{})) {
        self.moveRow(1, self.page_height);
    } else if (key.matchesAny(&.{ Key.home, Key.kp_home }, .{})) {
        self.row = self.firstRow();
    } else if (key.matchesAny(&.{ Key.end, Key.kp_end }, .{})) {
        self.moveRow(1, self.rowCount());
    } else if (key.matchesAny(&.{ Key.left, Key.kp_left }, .{})) {
        self.region = .pages;
    } else if (key.matchesAny(&.{ Key.enter, Key.kp_enter, Key.space }, .{})) {
        try self.activate(key.codepoint == Key.space);
    }
    return .none;
}

fn activate(self: *OptionsDialog, space: bool) !void {
    if (self.page == .keyboard) {
        if (space) return;
        const command = std.enums.values(Keymap.Command)[self.row];
        const text = try std.fmt.allocPrint(self.allocator, "{f}", .{self.values.keymap.bindings.get(command)});
        defer self.allocator.free(text);
        _ = try self.input.setText(text);
        self.editing = true;
        self.message.clearRetainingCapacity();
        return;
    }
    var list: std.ArrayList(Row) = .empty;
    defer list.deinit(self.allocator);
    try self.rows(&list);
    switch (list.items[self.row]) {
        .header, .note => {},
        .check => |check| check.value.* = !check.value.*,
        .scheme => |index| self.values.color_scheme = self.scheme_ids[index],
        .number => |number| {
            if (space) return;
            const text = try std.fmt.allocPrint(self.allocator, "{d}", .{number.value.*});
            defer self.allocator.free(text);
            _ = try self.input.setText(text);
            self.editing = true;
            self.message.clearRetainingCapacity();
        },
    }
}

fn editKey(self: *OptionsDialog, key: Key) !Result {
    if (key.matches(Key.escape, .{})) {
        self.editing = false;
        self.message.clearRetainingCapacity();
        return .none;
    }
    if (key.matchesAny(&.{ Key.enter, Key.kp_enter }, .{})) {
        try self.finishEdit();
        return .none;
    }
    _ = try self.input.handleKey(key);
    return .none;
}

fn finishEdit(self: *OptionsDialog) !void {
    const text = self.input.value();
    if (self.page == .keyboard) {
        const command = std.enums.values(Keymap.Command)[self.row];
        const bindings = Keymap.parseBindings(text) catch |err| {
            switch (err) {
                error.InvalidKey => self.setMessage(true, "Not a key: write keys such as Ctrl+Shift+B, separated by ';'.", .{}),
                error.TooManyKeys => self.setMessage(true, "At most {d} keys per command.", .{Keymap.max_bindings}),
            }
            return;
        };
        self.values.keymap.bindings.set(command, bindings);
        self.editing = false;
        if (self.values.keymap.conflict(command, bindings)) |other| {
            self.setMessage(false, "Also bound to \"{s}\"; the first in the list wins.", .{other.label()});
        } else {
            self.message.clearRetainingCapacity();
        }
        return;
    }
    var list: std.ArrayList(Row) = .empty;
    defer list.deinit(self.allocator);
    try self.rows(&list);
    const number = list.items[self.row].number;
    const value = std.fmt.parseInt(u8, std.mem.trim(u8, text, " "), 10) catch {
        self.setMessage(true, "Enter a number from 0 to 99.", .{});
        return;
    };
    if (value > 99) {
        self.setMessage(true, "Enter a number from 0 to 99.", .{});
        return;
    }
    number.value.* = value;
    self.editing = false;
    self.message.clearRetainingCapacity();
}

pub fn paste(self: *OptionsDialog, text: []const u8) !void {
    if (self.editing) _ = try self.input.insert(text);
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

pub fn draw(self: *OptionsDialog, area: vaxis.Window, theme: Theme, arena: Allocator) !void {
    const width: u16 = @min(area.width, 84);
    const height: u16 = @min(area.height, 24);
    if (width < 40 or height < 10) return;
    const x: u16 = (area.width - width) / 2;
    const y: u16 = (area.height - height) / 2;
    const box = area.child(.{
        .x_off = x,
        .y_off = y,
        .width = width,
        .height = height,
        .border = .{ .where = .all, .style = theme.border_focused },
    });
    box.clear();
    const top = area.child(.{ .x_off = x + 2, .y_off = y, .width = width -| 4, .height = 1 });
    _ = top.printSegment(.{ .text = " Options ", .style = theme.border_focused }, .{ .wrap = .none });

    // Page list.
    const list_width: u16 = 18;
    self.pages_rect = .of(box.child(.{ .width = list_width, .height = @intCast(std.enums.values(Page).len) }));
    for (std.enums.values(Page), 0..) |page, i| {
        const selected = page == self.page;
        var style: vaxis.Style = .{};
        if (selected) style = if (self.region == .pages) theme.selected else .{ .bold = true };
        const row = box.child(.{ .x_off = 0, .y_off = @intCast(i), .width = list_width, .height = 1 });
        if (selected and self.region == .pages) row.fill(.{ .style = style });
        _ = row.printSegment(.{ .text = page.title(), .style = style }, .{ .col_offset = 1, .wrap = .none });
    }
    var sep_row: u16 = 0;
    while (sep_row < box.height -| 2) : (sep_row += 1) {
        box.writeCell(list_width, sep_row, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = theme.border });
    }

    const content = box.child(.{ .x_off = list_width + 2, .y_off = 0, .width = box.width -| (list_width + 2), .height = box.height -| 3 });
    self.page_height = @max(1, content.height);
    self.rows_rect = .of(content);
    if (self.follow_row) {
        if (self.row < self.top) self.top = self.row;
        if (self.row >= self.top + content.height) self.top = self.row + 1 - content.height;
    }
    if (self.page == .keyboard) {
        try self.drawKeyboard(content, theme, arena);
    } else {
        try self.drawRows(content, theme, arena);
    }

    // Message and buttons.
    const message_row = box.child(.{ .y_off = box.height -| 2, .height = 1 });
    if (self.message.items.len > 0) {
        const style = if (self.message_is_error) theme.message_error else theme.message_warning;
        _ = message_row.printSegment(.{ .text = self.message.items, .style = style }, .{ .col_offset = 1, .wrap = .none });
    } else {
        const hint: []const u8 = if (self.editing)
            "Enter keeps the text, Escape drops it"
        else
            "Tab moves between the lists and buttons; Space/Enter changes; Escape cancels";
        _ = message_row.printSegment(.{ .text = hint, .style = theme.line_number }, .{ .col_offset = 1, .wrap = .none });
    }
    const button_row = box.child(.{ .y_off = box.height -| 1, .height = 1 });
    var col: u16 = 1;
    self.button_hits.clear();
    for (self.buttons()) |button| {
        const label = try std.fmt.allocPrint(arena, "[ {s} ]", .{button.label()});
        // OK, Cancel and Apply sit on the right, as in a QDialogButtonBox.
        if (button == .ok) col = @max(col, button_row.width -| 30);
        const focused = self.region == .buttons and self.button == button;
        const style: vaxis.Style = if (focused) theme.selected else .{ .bold = button == .ok };
        _ = button_row.printSegment(.{ .text = label, .style = style }, .{ .col_offset = col, .wrap = .none });
        self.button_hits.add(.{ .x = button_row.x_off + col, .y = button_row.y_off, .width = @intCast(label.len), .height = 1 }, button);
        col += @intCast(label.len + 1);
    }
}

fn drawRows(self: *OptionsDialog, content: vaxis.Window, theme: Theme, arena: Allocator) !void {
    var list: std.ArrayList(Row) = .empty;
    defer list.deinit(self.allocator);
    try self.rows(&list);
    var screen_row: u16 = 0;
    while (screen_row < content.height) : (screen_row += 1) {
        const index = self.top + screen_row;
        if (index >= list.items.len) break;
        const selected = index == self.row and self.region == .content;
        const line = content.child(.{ .y_off = screen_row, .height = 1 });
        const style: vaxis.Style = if (selected and !self.editing) theme.selected else .{};
        switch (list.items[index]) {
            .header => |text| _ = line.printSegment(.{ .text = text, .style = .{ .bold = true } }, .{ .wrap = .none }),
            .note => |text| _ = line.printSegment(.{ .text = text, .style = theme.line_number }, .{ .col_offset = 2, .wrap = .none }),
            .scheme => |scheme| {
                if (selected) line.fill(.{ .style = style });
                const id = self.scheme_ids[scheme];
                const picked = std.mem.eql(u8, id, self.values.color_scheme);
                const text = try std.fmt.allocPrint(arena, "  ({s}) {s}", .{ if (picked) "*" else " ", try text_layout.sanitize(arena, id) });
                _ = line.printSegment(.{ .text = text, .style = style }, .{ .wrap = .none });
            },
            .check => |check| {
                if (selected) line.fill(.{ .style = style });
                const text = try std.fmt.allocPrint(arena, "  [{s}] {s}", .{ if (check.value.*) "x" else " ", check.label });
                _ = line.printSegment(.{ .text = text, .style = style }, .{ .wrap = .none });
            },
            .number => |number| {
                if (selected and !self.editing) line.fill(.{ .style = style });
                const label = try std.fmt.allocPrint(arena, "  {s} ", .{number.label});
                const after = line.printSegment(.{ .text = label, .style = style }, .{ .wrap = .none });
                const field = line.child(.{ .x_off = after.col, .width = 6 });
                if (selected and self.editing) {
                    self.input.draw(field, theme, true);
                } else {
                    const text = try std.fmt.allocPrint(arena, "{d}", .{number.value.*});
                    _ = field.printSegment(.{ .text = text, .style = if (selected) style else theme.input }, .{ .wrap = .none });
                }
            },
        }
    }
}

fn drawKeyboard(self: *OptionsDialog, content: vaxis.Window, theme: Theme, arena: Allocator) !void {
    const commands = std.enums.values(Keymap.Command);
    const label_width: u16 = 24;
    const header = content.child(.{ .height = 1 });
    _ = header.printSegment(.{ .text = "Command", .style = .{ .bold = true } }, .{ .wrap = .none });
    _ = header.printSegment(.{ .text = "Shortcuts", .style = .{ .bold = true } }, .{ .col_offset = label_width, .wrap = .none });
    const list = content.child(.{ .y_off = 1, .height = content.height -| 1 });
    self.page_height = @max(1, list.height);
    self.rows_rect = .of(list);
    if (self.follow_row) {
        if (self.row < self.top) self.top = self.row;
        if (self.row >= self.top + list.height) self.top = self.row + 1 - list.height;
    }
    var screen_row: u16 = 0;
    while (screen_row < list.height) : (screen_row += 1) {
        const index = self.top + screen_row;
        if (index >= commands.len) break;
        const command = commands[index];
        const selected = index == self.row and self.region == .content;
        const line = list.child(.{ .y_off = screen_row, .height = 1 });
        const style: vaxis.Style = if (selected and !self.editing) theme.selected else .{};
        if (selected and !self.editing) line.fill(.{ .style = style });
        _ = line.printSegment(.{ .text = command.label(), .style = style }, .{ .wrap = .none });
        const field = line.child(.{ .x_off = label_width, .width = line.width -| label_width });
        if (selected and self.editing) {
            self.input.draw(field, theme, true);
            continue;
        }
        const bindings = self.values.keymap.bindings.get(command);
        var key_style = style;
        // Changed keys are bold, as in LiteIDE's list.
        if (!bindings.eql(Keymap.defaultBindings(command))) key_style.bold = true;
        const text = try std.fmt.allocPrint(arena, "{f}", .{bindings});
        _ = field.printSegment(.{ .text = text, .style = key_style }, .{ .wrap = .none });
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn press_key(dialog: *OptionsDialog, codepoint: u21, mods: Key.Modifiers) !Result {
    return dialog.handleKey(.{ .codepoint = codepoint, .mods = mods, .text = if (codepoint >= 0x20 and codepoint < 0x7f and !mods.ctrl and !mods.alt) &[_]u8{@intCast(codepoint)} else null });
}

fn typeText(dialog: *OptionsDialog, text: []const u8) !void {
    for (text) |c| _ = try dialog.handleKey(.{ .codepoint = c, .text = (&c)[0..1] });
}

test "check boxes toggle and OK applies the copy" {
    var dialog: OptionsDialog = .init(testing.allocator);
    defer dialog.deinit();
    dialog.show(.{ .editor = .{}, .general = .{}, .output = .{}, .language_servers = .{}, .color_scheme = "terminal", .keymap = .default });
    _ = try press_key(&dialog, Key.down, .{}); // Editor
    _ = try press_key(&dialog, Key.tab, .{});
    try testing.expectEqual(1, dialog.row); // the first check box, after the header
    _ = try press_key(&dialog, Key.space, .{});
    try testing.expect(!dialog.values.editor.auto_braces.brace);
    // The prefix length: Enter edits, Enter keeps.
    var i: usize = 0;
    while (i < 8) : (i += 1) _ = try press_key(&dialog, Key.down, .{});
    try testing.expectEqual(10, dialog.row);
    _ = try press_key(&dialog, Key.enter, .{});
    try testing.expect(dialog.editing);
    _ = try press_key(&dialog, 'a', .{ .ctrl = true });
    try typeText(&dialog, "x");
    _ = try press_key(&dialog, Key.enter, .{});
    try testing.expect(dialog.message_is_error);
    _ = try press_key(&dialog, 'a', .{ .ctrl = true });
    try typeText(&dialog, "3");
    _ = try press_key(&dialog, Key.enter, .{});
    try testing.expectEqual(3, dialog.values.editor.completion_prefix_length);
    _ = try press_key(&dialog, Key.tab, .{});
    try testing.expectEqual(Result{ .apply = .{ .close = true } }, try press_key(&dialog, Key.enter, .{}));
}

test "keys are edited, checked and reset" {
    var dialog: OptionsDialog = .init(testing.allocator);
    defer dialog.deinit();
    dialog.show(.{ .editor = .{}, .general = .{}, .output = .{}, .language_servers = .{}, .color_scheme = "terminal", .keymap = .default });
    dialog.switchPage(.keyboard);
    dialog.region = .content;
    dialog.row = @backingInt(Keymap.Command.duplicate);
    _ = try press_key(&dialog, Key.enter, .{});
    try testing.expectEqualStrings("Ctrl+Shift+D", dialog.input.value());
    _ = try press_key(&dialog, 'a', .{ .ctrl = true });
    try typeText(&dialog, "Ctrl+B");
    _ = try press_key(&dialog, Key.enter, .{});
    try testing.expect(!dialog.editing);
    try testing.expect(!dialog.message_is_error);
    try testing.expect(std.mem.indexOf(u8, dialog.message.items, "Build") != null);
    try testing.expect(dialog.values.keymap.bindings.get(.duplicate).eql(try Keymap.parseBindings("Ctrl+B")));
    _ = try dialog.press(.reset);
    try testing.expect(dialog.values.keymap.bindings.get(.duplicate).eql(Keymap.defaultBindings(.duplicate)));
    try testing.expectEqual(Result.close, try press_key(&dialog, Key.escape, .{}));
}

test "a color scheme is picked and Edit asks for its file" {
    var dialog: OptionsDialog = .init(testing.allocator);
    defer dialog.deinit();
    const ids = try testing.allocator.alloc([]u8, 2);
    ids[0] = try testing.allocator.dupe(u8, "one-dark");
    ids[1] = try testing.allocator.dupe(u8, "terminal");
    dialog.setSchemes(ids, null);
    dialog.show(.{ .editor = .{}, .general = .{}, .output = .{}, .language_servers = .{}, .color_scheme = "terminal", .keymap = .default });
    dialog.switchPage(.color_style);
    try testing.expectEqual(1, dialog.row); // after the header
    dialog.region = .content;
    _ = try press_key(&dialog, Key.space, .{});
    try testing.expectEqualStrings("one-dark", dialog.values.color_scheme);
    try testing.expectEqualSlices(Button, &.{ .edit, .ok, .cancel, .apply }, dialog.buttons());
    try testing.expectEqual(Result.edit_scheme, try dialog.press(.edit));
}
