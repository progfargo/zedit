//! A one-line text field with QLineEdit's editing keys: Left/Right (Shift
//! extends, a selection collapses to its side), Ctrl+Left/Right by word,
//! Home/End, Backspace/Delete, Ctrl+Backspace/Delete by word, Ctrl+A, and
//! Ctrl+C/X/V with the shared clipboard.
//!
//! The mouse places the cursor (Shift extends the selection), dragging
//! selects, a double click selects a word and a triple click the whole
//! text, as in QLineEdit.

const std = @import("std");
const vaxis = @import("vaxis");
const Clipboard = @import("Clipboard.zig");
const text_layout = @import("text_layout.zig");
const Theme = @import("theme.zig").Theme;
const mouse = @import("mouse.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const LineEdit = @This();

allocator: Allocator,
text: std.ArrayList(u8) = .empty,
cursor: usize = 0,
/// The selection runs from here to the cursor.
anchor: ?usize = null,
clipboard: ?*Clipboard = null,
/// First screen column shown.
scroll: usize = 0,
width_method: text_layout.WidthMethod = .wcwidth,
/// Where the field was drawn last.
rect: mouse.Rect = .{},
/// The word a double click selected, which a drag extends by words.
word_anchor: ?Range = null,

pub const Result = enum {
    ignored,
    handled,
    /// The text changed.
    changed,
};

pub fn init(allocator: Allocator) LineEdit {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *LineEdit) void {
    self.text.deinit(self.allocator);
    self.* = undefined;
}

pub fn value(self: LineEdit) []const u8 {
    return self.text.items;
}

/// Replaces the text and puts the cursor at its end. Returns whether the
/// text changed (QLineEdit::setText emits textChanged only then).
pub fn setText(self: *LineEdit, text: []const u8) Allocator.Error!bool {
    const changed = !std.mem.eql(u8, self.text.items, text);
    self.text.clearRetainingCapacity();
    try appendSingleLine(self.allocator, &self.text, text);
    self.cursor = self.text.items.len;
    self.anchor = null;
    return changed;
}

pub fn selectAll(self: *LineEdit) void {
    self.anchor = 0;
    self.cursor = self.text.items.len;
}

const Range = struct { start: usize, end: usize };

fn selection(self: LineEdit) ?Range {
    const anchor = self.anchor orelse return null;
    if (anchor == self.cursor) return null;
    return .{ .start = @min(anchor, self.cursor), .end = @max(anchor, self.cursor) };
}

/// Inserts `text` over the selection; line breaks become spaces, since the
/// field holds one line.
pub fn insert(self: *LineEdit, text: []const u8) Allocator.Error!Result {
    var single: std.ArrayList(u8) = .empty;
    defer single.deinit(self.allocator);
    try appendSingleLine(self.allocator, &single, text);
    const had_selection = self.selection() != null;
    if (single.items.len == 0 and !had_selection) return .handled;
    self.deleteSelection();
    try self.text.insertSlice(self.allocator, self.cursor, single.items);
    self.cursor += single.items.len;
    return .changed;
}

fn appendSingleLine(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '\r' => {
                try out.append(allocator, ' ');
                if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
            },
            '\n' => try out.append(allocator, ' '),
            else => |c| try out.append(allocator, c),
        }
    }
}

fn deleteSelection(self: *LineEdit) void {
    const range = self.selection() orelse {
        self.anchor = null;
        return;
    };
    self.text.replaceRangeAssumeCapacity(range.start, range.end - range.start, &.{});
    self.cursor = range.start;
    self.anchor = null;
}

fn deleteTo(self: *LineEdit, other: usize) Result {
    if (self.selection() != null) {
        self.deleteSelection();
        return .changed;
    }
    self.anchor = null;
    if (other == self.cursor) return .handled;
    const start = @min(other, self.cursor);
    const end = @max(other, self.cursor);
    self.text.replaceRangeAssumeCapacity(start, end - start, &.{});
    self.cursor = start;
    return .changed;
}

fn moveTo(self: *LineEdit, position: usize, extend: bool) Result {
    if (extend) {
        if (self.anchor == null) self.anchor = self.cursor;
    } else {
        self.anchor = null;
    }
    self.cursor = position;
    return .handled;
}

pub fn handleKey(self: *LineEdit, key: Key) Allocator.Error!Result {
    const text = self.text.items;
    const none: Key.Modifiers = .{};
    const shift: Key.Modifiers = .{ .shift = true };
    const ctrl: Key.Modifiers = .{ .ctrl = true };
    const ctrl_shift: Key.Modifiers = .{ .ctrl = true, .shift = true };

    if (key.matches('a', ctrl)) {
        self.selectAll();
        return .handled;
    }
    if (key.matches('c', ctrl) or key.matches(Key.insert, ctrl)) {
        if (self.selection()) |range| if (self.clipboard) |clipboard| try clipboard.setText(text[range.start..range.end]);
        return .handled;
    }
    if (key.matches('x', ctrl) or key.matches(Key.delete, shift)) {
        const range = self.selection() orelse return .handled;
        if (self.clipboard) |clipboard| try clipboard.setText(text[range.start..range.end]);
        self.deleteSelection();
        return .changed;
    }
    if (key.matches('v', ctrl) or key.matches(Key.insert, shift)) {
        const clipboard = self.clipboard orelse return .handled;
        return self.insert(clipboard.text.items);
    }

    if (key.matchesAny(&.{ Key.left, Key.kp_left }, none)) {
        if (self.selection()) |range| return self.moveTo(range.start, false);
        return self.moveTo(text_layout.prevBoundary(text, self.cursor), false);
    }
    if (key.matchesAny(&.{ Key.right, Key.kp_right }, none)) {
        if (self.selection()) |range| return self.moveTo(range.end, false);
        return self.moveTo(if (self.cursor < text.len) text_layout.nextBoundary(text, self.cursor) else self.cursor, false);
    }
    if (key.matchesAny(&.{ Key.left, Key.kp_left }, shift)) return self.moveTo(text_layout.prevBoundary(text, self.cursor), true);
    if (key.matchesAny(&.{ Key.right, Key.kp_right }, shift)) {
        return self.moveTo(if (self.cursor < text.len) text_layout.nextBoundary(text, self.cursor) else self.cursor, true);
    }
    if (key.matchesAny(&.{ Key.left, Key.kp_left }, ctrl)) return self.moveTo(text_layout.wordLeft(text, self.cursor), false);
    if (key.matchesAny(&.{ Key.right, Key.kp_right }, ctrl)) return self.moveTo(text_layout.wordRight(text, self.cursor), false);
    if (key.matchesAny(&.{ Key.left, Key.kp_left }, ctrl_shift)) return self.moveTo(text_layout.wordLeft(text, self.cursor), true);
    if (key.matchesAny(&.{ Key.right, Key.kp_right }, ctrl_shift)) return self.moveTo(text_layout.wordRight(text, self.cursor), true);
    if (key.matchesAny(&.{ Key.home, Key.kp_home }, none)) return self.moveTo(0, false);
    if (key.matchesAny(&.{ Key.end, Key.kp_end }, none)) return self.moveTo(text.len, false);
    if (key.matchesAny(&.{ Key.home, Key.kp_home }, shift)) return self.moveTo(0, true);
    if (key.matchesAny(&.{ Key.end, Key.kp_end }, shift)) return self.moveTo(text.len, true);

    if (key.matches(Key.backspace, none) or key.matches(Key.backspace, shift)) {
        return self.deleteTo(if (self.cursor > 0) text_layout.prevBoundary(text, self.cursor) else 0);
    }
    if (key.matchesAny(&.{ Key.delete, Key.kp_delete }, none)) {
        return self.deleteTo(if (self.cursor < text.len) text_layout.nextBoundary(text, self.cursor) else self.cursor);
    }
    if (key.matches(Key.backspace, ctrl)) return self.deleteTo(text_layout.wordLeft(text, self.cursor));
    if (key.matchesAny(&.{ Key.delete, Key.kp_delete }, ctrl)) return self.deleteTo(text_layout.wordRight(text, self.cursor));

    if (key.text) |typed| {
        if (!key.mods.ctrl and !key.mods.alt and !key.mods.super and isPrintable(typed)) return self.insert(typed);
    }
    return .ignored;
}

fn isPrintable(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// Draws the field into a one-row window, scrolled to show the cursor.
/// The cursor position under the event's column, clamped to the field.
fn positionAt(self: LineEdit, e: mouse.Event) usize {
    const x = std.math.clamp(e.x(self.rect), 0, @as(i32, self.rect.width));
    return text_layout.cursorAtColumn(self.text.items, self.scroll + @as(usize, @intCast(x)), self.width_method);
}

/// A press in the field; false if it is not over the field.
pub fn mousePress(self: *LineEdit, e: mouse.Event) bool {
    if (!e.in(self.rect)) return false;
    if (e.button != .left) return true;
    const position = self.positionAt(e);
    self.word_anchor = null;
    switch (e.clicks) {
        1 => _ = self.moveTo(position, e.shift),
        2 => {
            const word = wordAt(self.text.items, position);
            self.anchor = word.start;
            self.cursor = word.end;
            self.word_anchor = word;
        },
        else => self.selectAll(),
    }
    return true;
}

/// Moving with the button held after a press in the field.
pub fn mouseDrag(self: *LineEdit, e: mouse.Event) void {
    const position = self.positionAt(e);
    if (self.word_anchor) |word| {
        const other = wordAt(self.text.items, position);
        if (position < word.start) {
            self.anchor = word.end;
            self.cursor = other.start;
        } else {
            self.anchor = word.start;
            self.cursor = @max(word.end, other.end);
        }
        return;
    }
    if (self.anchor == null) self.anchor = self.cursor;
    self.cursor = position;
}

/// The word around `position`, or the run of separators or blanks there.
fn wordAt(text: []const u8, position: usize) Range {
    const Class = enum { word, separator, blank };
    const classOf = struct {
        fn f(c: u8) Class {
            if (text_layout.isBlank(c)) return .blank;
            if (text_layout.isWordSeparator(c)) return .separator;
            return .word;
        }
    }.f;
    if (text.len == 0) return .{ .start = 0, .end = 0 };
    const at = if (position < text.len) position else text.len - 1;
    const class = classOf(text[at]);
    var start = at;
    while (start > 0 and classOf(text[start - 1]) == class) start -= 1;
    var end = at + 1;
    while (end < text.len and classOf(text[end]) == class) end += 1;
    return .{ .start = start, .end = end };
}

pub fn draw(self: *LineEdit, win: vaxis.Window, theme: Theme, focused: bool) void {
    self.rect = .of(win);
    if (win.width == 0) return;
    win.fill(.{ .style = theme.input });
    const text = self.text.items;
    const cursor_column = text_layout.columnOf(text, self.cursor, self.width_method);
    const cursor_width = if (self.cursor < text.len) text_layout.widthAt(text, self.cursor, self.width_method) else 1;
    if (cursor_column < self.scroll) self.scroll = cursor_column;
    if (cursor_column + cursor_width > self.scroll + win.width) self.scroll = cursor_column + cursor_width - win.width;

    const selected = self.selection();
    var column: usize = 0;
    var units = text_layout.UnitIterator.init(text);
    while (units.next()) |unit| {
        const width = unit.width(text, column, self.width_method);
        defer column += width;
        if (column < self.scroll) continue;
        if (column + width > self.scroll + win.width) break;
        var style = theme.input;
        if (selected) |range| {
            if (unit.start >= range.start and unit.start < range.end) {
                if (theme.selection.bg != .default) style.bg = theme.selection.bg;
                if (theme.selection.reverse) style.reverse = true;
            }
        }
        const x: u16 = @intCast(column - self.scroll);
        switch (unit.kind) {
            .grapheme => win.writeCell(x, 0, .{ .char = .{ .grapheme = unit.bytes(text), .width = @intCast(width) }, .style = style }),
            .tab => for (0..width) |i| win.writeCell(x + @as(u16, @intCast(i)), 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style }),
            .control, .invalid => {
                const placeholder: []const u8 = if (unit.kind == .control) text_layout.controlText(text[unit.start]) else text_layout.invalidText(text[unit.start]);
                var special = theme.special_char;
                special.bg = style.bg;
                special.reverse = style.reverse or special.reverse;
                for (placeholder, 0..) |*c, i| {
                    if (x + i >= win.width) break;
                    win.writeCell(x + @as(u16, @intCast(i)), 0, .{ .char = .{ .grapheme = c[0..1], .width = 1 }, .style = special });
                }
            },
        }
    }
    if (focused) win.showCursor(@intCast(cursor_column - self.scroll), 0);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn press(field: *LineEdit, codepoint: u21, mods: Key.Modifiers) !Result {
    return field.handleKey(.{ .codepoint = codepoint, .mods = mods });
}

test "editing keys follow QLineEdit" {
    var clipboard: Clipboard = .init(testing.allocator);
    defer clipboard.deinit();
    var field: LineEdit = .init(testing.allocator);
    defer field.deinit();
    field.clipboard = &clipboard;

    _ = try field.setText("foo bar");
    try testing.expectEqual(Result.handled, try press(&field, Key.left, .{ .ctrl = true }));
    try testing.expectEqual(4, field.cursor);
    _ = try press(&field, Key.end, .{ .shift = true });
    try testing.expectEqual(Result.handled, try press(&field, 'c', .{ .ctrl = true }));
    try testing.expectEqualStrings("bar", clipboard.text.items);
    // Left on a selection goes to its start.
    _ = try press(&field, Key.left, .{});
    try testing.expectEqual(4, field.cursor);
    try testing.expectEqual(Result.changed, try press(&field, Key.backspace, .{ .ctrl = true }));
    try testing.expectEqualStrings("bar", field.value());

    field.selectAll();
    try testing.expectEqual(Result.changed, try field.handleKey(.{ .codepoint = 'x', .text = "x" }));
    try testing.expectEqualStrings("x", field.value());
    try testing.expectEqual(Result.changed, try press(&field, 'v', .{ .ctrl = true }));
    try testing.expectEqualStrings("xbar", field.value());
    try testing.expectEqual(Result.changed, try field.insert("a\r\nb"));
    try testing.expectEqualStrings("xbara b", field.value());
    try testing.expect(!try field.setText("xbara b"));
    try testing.expectEqual(Result.ignored, try press(&field, Key.enter, .{}));
}
