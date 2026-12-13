//! The find/replace panel under the editor, after LiteIDE's FindEditor:
//! a find field, a replace field shown in replace mode, the four options
//! (defaults as in LiteIDE: whole word, match case and wrap around on,
//! regular expression off) and a status: "Ready", "Not found",
//! "Ln:N Col:N", "Replace:N" or the regular expression's error.
//!
//! The options are compiled whenever the find text or an option changes
//! (findOptionChanged); Find Next/Previous keep working with them after
//! the panel is closed. LiteIDE stores the options in its settings; zedit
//! keeps them for the session.

const std = @import("std");
const vaxis = @import("vaxis");
const LineEdit = @import("LineEdit.zig");
const Clipboard = @import("Clipboard.zig");
const Regex = @import("Regex.zig");
const search = @import("search.zig");
const Theme = @import("theme.zig").Theme;
const mouse = @import("mouse.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const FindPanel = @This();

allocator: Allocator,
visible: bool = false,
replace_mode: bool = false,
find_field: LineEdit,
replace_field: LineEdit,
/// The field that has the focus while the panel has it.
field: Field = .find,

match_word: bool = true,
match_case: bool = true,
regex: bool = false,
wrap_around: bool = true,

/// Compiled options; null while the find text is empty or the regular
/// expression is invalid.
finder: ?search.Finder = null,
status: std.ArrayList(u8) = .empty,
status_kind: StatusKind = .normal,
/// The check boxes as drawn last, and the part the left button went down
/// on.
hits: mouse.Hits(Option, 8) = .{},
pressed: ?Pressed = null,

const Option = enum { word, case, regex, wrap, replace };
const Pressed = union(enum) { field, option: Option };

pub const Field = enum { find, replace };
pub const StatusKind = enum { normal, failure };

pub const Action = enum {
    none,
    find_next,
    replace,
    replace_all,
    /// The panel should give the focus back to the editor.
    close,
};

pub fn init(allocator: Allocator) FindPanel {
    return .{
        .allocator = allocator,
        .find_field = .init(allocator),
        .replace_field = .init(allocator),
    };
}

pub fn setClipboard(self: *FindPanel, clipboard: *Clipboard) void {
    self.find_field.clipboard = clipboard;
    self.replace_field.clipboard = clipboard;
}

pub fn deinit(self: *FindPanel) void {
    if (self.finder) |*f| f.deinit();
    self.find_field.deinit();
    self.replace_field.deinit();
    self.status.deinit(self.allocator);
    self.* = undefined;
}

/// Whether Find Next and the replace actions do anything
/// (FindOption::isValid).
pub fn hasPattern(self: FindPanel) bool {
    return self.find_field.value().len > 0;
}

pub fn replaceText(self: FindPanel) []const u8 {
    return self.replace_field.value();
}

/// FindEditor::setVisible(true): `seed` (the editor's selection or word)
/// replaces the find text unless empty; the find field gets the focus with
/// its text selected.
pub fn show(self: *FindPanel, seed: []const u8) !void {
    self.visible = true;
    if (seed.len > 0 and try self.find_field.setText(seed)) try self.optionChanged();
    self.field = .find;
    self.find_field.selectAll();
}

pub fn hide(self: *FindPanel) void {
    self.visible = false;
}

/// FindEditor::findOptionChanged.
pub fn optionChanged(self: *FindPanel) !void {
    if (self.finder) |*f| f.deinit();
    self.finder = null;
    try self.setStatus(.normal, "Ready", .{});
    if (!self.hasPattern()) return;
    var diagnostic: Regex.Diagnostic = .{};
    self.finder = search.Finder.init(self.allocator, .{
        .text = self.find_field.value(),
        .match_word = self.match_word,
        .match_case = self.match_case,
        .regex = self.regex,
    }, &diagnostic) catch |err| switch (err) {
        error.InvalidPattern => {
            try self.setStatus(.failure, "{s}", .{diagnostic.message});
            return;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
}

pub fn setStatus(self: *FindPanel, kind: StatusKind, comptime fmt: []const u8, args: anytype) !void {
    self.status.clearRetainingCapacity();
    try self.status.print(self.allocator, fmt, args);
    self.status_kind = kind;
}

/// Pasted text goes to the focused field.
pub fn paste(self: *FindPanel, text: []const u8) !void {
    const field = self.focusedField();
    if (try field.insert(text) == .changed and self.field == .find) try self.optionChanged();
}

fn focusedField(self: *FindPanel) *LineEdit {
    return if (self.field == .find) &self.find_field else &self.replace_field;
}

/// The letters the panel takes with Alt, before the menu mnemonics.
pub const alt_keys = "wcrah";

/// Keys while the panel has the focus.
pub fn handleKey(self: *FindPanel, key: Key) !Action {
    const alt: Key.Modifiers = .{ .alt = true };
    if (key.matches(Key.enter, alt) or key.matches(Key.kp_enter, alt)) {
        return if (self.replace_mode) .replace_all else .none;
    }
    // QLineEdit::returnPressed: the find field finds, the replace field
    // replaces.
    if (key.codepoint == Key.enter or key.codepoint == Key.kp_enter) {
        return if (self.field == .find) .find_next else .replace;
    }
    if (key.matches(Key.tab, .{}) or key.matches(Key.tab, .{ .shift = true })) {
        if (self.replace_mode) self.field = if (self.field == .find) .replace else .find;
        return .none;
    }
    if (key.matches(Key.escape, .{})) return .close;
    if (key.matches('w', alt)) return self.toggle(&self.match_word);
    if (key.matches('c', alt)) return self.toggle(&self.match_case);
    if (key.matches('r', alt)) return self.toggle(&self.regex);
    if (key.matches('a', alt)) return self.toggle(&self.wrap_around);
    if (key.matches('h', alt)) {
        self.setReplaceMode(!self.replace_mode);
        return .none;
    }

    if (try self.focusedField().handleKey(key) == .changed and self.field == .find) try self.optionChanged();
    return .none;
}

/// A press, a drag or a release in the panel (or after a press in it).
/// QCheckBox toggles when the button is released over it.
pub fn handleMouse(self: *FindPanel, e: mouse.Event) !Action {
    switch (e.kind) {
        .press => {
            if (e.button != .left) return .none;
            self.pressed = null;
            if (self.find_field.mousePress(e)) {
                self.field = .find;
                self.pressed = .field;
            } else if (self.replace_mode and self.replace_field.mousePress(e)) {
                self.field = .replace;
                self.pressed = .field;
            } else if (self.hits.at(e)) |option| {
                self.pressed = .{ .option = option };
            }
        },
        .drag => if (self.pressed) |pressed| if (pressed == .field) self.focusedField().mouseDrag(e),
        .release => {
            const pressed = self.pressed orelse return .none;
            self.pressed = null;
            switch (pressed) {
                .field => {},
                .option => |option| if (self.hits.at(e) == option) return self.toggleOption(option),
            }
        },
        .motion => {},
    }
    return .none;
}

fn toggleOption(self: *FindPanel, option: Option) !Action {
    return switch (option) {
        .word => self.toggle(&self.match_word),
        .case => self.toggle(&self.match_case),
        .regex => self.toggle(&self.regex),
        .wrap => self.toggle(&self.wrap_around),
        .replace => {
            self.setReplaceMode(!self.replace_mode);
            return .none;
        },
    };
}

fn toggle(self: *FindPanel, option: *bool) !Action {
    option.* = !option.*;
    try self.optionChanged();
    return .none;
}

/// FindEditor::setReplaceMode.
pub fn setReplaceMode(self: *FindPanel, on: bool) void {
    self.replace_mode = on;
    if (!on) self.field = .find;
}

/// Rows the panel needs inside its border.
pub fn height(self: FindPanel) u16 {
    return if (self.replace_mode) 3 else 2;
}

pub fn draw(self: *FindPanel, win: vaxis.Window, theme: Theme, focused: bool) void {
    const label_width: u16 = 10;
    const hints_find = "Enter next  F3/Shift+F3";
    const hints_replace = "Enter replace  Alt+Enter all";
    const hint_width: u16 = @intCast(@max(hints_find.len, hints_replace.len) + 2);
    const show_hints = win.width >= label_width + hint_width + 20;
    const field_width: u16 = win.width -| label_width -| (if (show_hints) hint_width else 0);

    var row: u16 = 0;
    self.drawRow(win, row, "Find:", &self.find_field, field_width, if (show_hints) hints_find else "", theme, focused and self.field == .find);
    row += 1;
    if (self.replace_mode) {
        self.drawRow(win, row, "Replace:", &self.replace_field, field_width, if (show_hints) hints_replace else "", theme, focused and self.field == .replace);
        row += 1;
    }

    // Options and status.
    const options = [_]struct { on: bool, long: []const u8, short: []const u8, id: Option }{
        .{ .on = self.match_word, .long = "Whole word Alt+W", .short = "Word", .id = .word },
        .{ .on = self.match_case, .long = "Match case Alt+C", .short = "Case", .id = .case },
        .{ .on = self.regex, .long = "Regex Alt+R", .short = "Regex", .id = .regex },
        .{ .on = self.wrap_around, .long = "Wrap Alt+A", .short = "Wrap", .id = .wrap },
        .{ .on = self.replace_mode, .long = "Replace Alt+H", .short = "Repl", .id = .replace },
    };
    self.hits.clear();
    var long_width: usize = 0;
    for (options) |o| long_width += o.long.len + 6;
    const use_long = long_width + self.status.items.len + 2 <= win.width;
    var col: u16 = 0;
    for (options) |o| {
        const box = if (o.on) "[x] " else "[ ] ";
        const label = if (use_long) o.long else o.short;
        const res = win.printSegment(.{ .text = box }, .{ .row_offset = row, .col_offset = col, .wrap = .none });
        const res2 = win.printSegment(.{ .text = label }, .{ .row_offset = row, .col_offset = res.col, .wrap = .none });
        self.hits.add(.{ .x = win.x_off + col, .y = win.y_off + row, .width = res2.col -| col, .height = 1 }, o.id);
        col = res2.col + 2;
    }
    // The status goes at the end of the options row, or over the hints of
    // the find row when it does not fit there.
    const status_style = if (self.status_kind == .failure) theme.message_error else theme.line_number;
    const status = self.status.items;
    if (status.len + col <= win.width) {
        _ = win.printSegment(.{ .text = status, .style = status_style }, .{ .row_offset = row, .col_offset = @intCast(win.width - status.len), .wrap = .none });
    } else {
        const start: u16 = label_width + field_width + 1;
        const room = win.width -| start;
        const hint_row = win.child(.{ .x_off = start, .y_off = 0, .width = room, .height = 1 });
        hint_row.clear();
        const shown = status[0..@min(status.len, room)];
        _ = hint_row.printSegment(.{ .text = shown, .style = status_style }, .{ .col_offset = @intCast(room - shown.len), .wrap = .none });
    }
}

fn drawRow(self: *FindPanel, win: vaxis.Window, row: u16, label: []const u8, field: *LineEdit, field_width: u16, hints: []const u8, theme: Theme, focused: bool) void {
    _ = self;
    _ = win.printSegment(.{ .text = label }, .{ .row_offset = row, .wrap = .none });
    const field_win = win.child(.{ .x_off = 10, .y_off = row, .width = field_width, .height = 1 });
    field.draw(field_win, theme, focused);
    if (hints.len > 0) {
        _ = win.printSegment(.{ .text = hints, .style = theme.line_number }, .{ .row_offset = row, .col_offset = 10 + field_width + 2, .wrap = .none });
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "options compile on change and report regex errors" {
    var clipboard: Clipboard = .init(testing.allocator);
    defer clipboard.deinit();
    var panel: FindPanel = .init(testing.allocator);
    defer panel.deinit();
    panel.setClipboard(&clipboard);

    try panel.show("");
    try testing.expect(!panel.hasPattern());
    try testing.expect(panel.finder == null);
    try panel.show("foo");
    try testing.expect(panel.finder != null);
    try testing.expectEqualStrings("Ready", panel.status.items);

    // Typing replaces the selected seed.
    _ = try panel.handleKey(.{ .codepoint = '(', .text = "(" });
    try testing.expectEqualStrings("(", panel.find_field.value());
    _ = try panel.handleKey(.{ .codepoint = 'r', .mods = .{ .alt = true } });
    try testing.expect(panel.regex);
    try testing.expect(panel.finder == null);
    try testing.expectEqualStrings("missing closing parenthesis", panel.status.items);

    try testing.expectEqual(Action.find_next, try panel.handleKey(.{ .codepoint = Key.enter }));
    try testing.expectEqual(Action.none, try panel.handleKey(.{ .codepoint = Key.enter, .mods = .{ .alt = true } }));
    panel.setReplaceMode(true);
    _ = try panel.handleKey(.{ .codepoint = Key.tab });
    try testing.expectEqual(Field.replace, panel.field);
    try testing.expectEqual(Action.replace, try panel.handleKey(.{ .codepoint = Key.enter }));
    try testing.expectEqual(Action.replace_all, try panel.handleKey(.{ .codepoint = Key.enter, .mods = .{ .alt = true } }));
    try testing.expectEqual(Action.close, try panel.handleKey(.{ .codepoint = Key.escape }));
}
