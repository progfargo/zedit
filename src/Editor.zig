//! The text editing panel: one open buffer, its cursor and scroll position.
//!
//! The cursor is (row, col) with `col` a byte index into the line's content.
//! A line's content excludes its line ending ("\n" or "\r\n"), so the cursor
//! can never land between '\r' and '\n'.

const std = @import("std");
const vaxis = @import("vaxis");
const Rope = @import("Rope.zig");
const text_layout = @import("text_layout.zig");
const file_save = @import("file_save.zig");
const Theme = @import("theme.zig").Theme;
const syntax = @import("syntax.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const Editor = @This();

pub const LineEnding = enum {
    lf,
    crlf,

    pub fn bytes(self: LineEnding) []const u8 {
        return switch (self) {
            .lf => "\n",
            .crlf => "\r\n",
        };
    }

    pub fn name(self: LineEnding) []const u8 {
        return switch (self) {
            .lf => "LF",
            .crlf => "CRLF",
        };
    }
};

pub const Indent = enum {
    spaces,
    tabs,

    pub fn name(self: Indent) []const u8 {
        return switch (self) {
            .spaces => "Spaces",
            .tabs => "Tabs",
        };
    }
};

allocator: Allocator,
rope: Rope,
path: ?[]u8 = null,
modified: bool = false,

/// Used for lines inserted by the editor; detected from the file on open.
line_ending: LineEnding = .lf,
/// What the Tab key inserts; detected from the file on open.
indent: Indent = .spaces,
/// Must match the method libvaxis uses to measure graphemes on screen.
width_method: text_layout.WidthMethod = .wcwidth,

row: usize = 0,
col: usize = 0,
/// Screen column to keep when moving vertically through shorter lines.
goal_column: ?usize = null,

scroll_row: usize = 0,
scroll_column: usize = 0,
view_height: usize = 1,
/// False after Ctrl+Up/Down or Ctrl+PgUp/PgDn scrolled the view away from
/// the cursor; any other key brings the cursor back into view.
follow_cursor: bool = true,

/// Scratch copy of one line, reused by the key handlers.
line_buffer: std.ArrayList(u8) = .empty,

language: syntax.Language = .plain,
/// `line_states.items[i]` is the highlighter state at the start of line
/// i + 1, known for a prefix of the file. Only kept for languages whose
/// constructs span lines; cut back whenever the text changes.
line_states: std.ArrayList(syntax.State) = .empty,
highlight_buffer: std.ArrayList(u8) = .empty,
spans: std.ArrayList(syntax.Span) = .empty,

pub fn init(allocator: Allocator) Allocator.Error!Editor {
    return .{
        .allocator = allocator,
        .rope = try Rope.init(allocator),
    };
}

pub fn deinit(self: *Editor) void {
    self.rope.deinit();
    if (self.path) |path| self.allocator.free(path);
    self.line_buffer.deinit(self.allocator);
    self.line_states.deinit(self.allocator);
    self.highlight_buffer.deinit(self.allocator);
    self.spans.deinit(self.allocator);
    self.* = undefined;
}

pub fn open(self: *Editor, io: std.Io, path: []const u8) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    var new_rope = Rope.fromReader(self.allocator, &reader.interface) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |e| return e,
    };
    errdefer new_rope.deinit();
    const new_path = try self.allocator.dupe(u8, path);

    self.rope.deinit();
    self.rope = new_rope;
    if (self.path) |old_path| self.allocator.free(old_path);
    self.path = new_path;
    self.modified = false;
    self.line_ending = detectLineEnding(self.rope);
    self.indent = detectIndent(self.rope, path);
    self.language = syntax.languageForPath(path);
    self.line_states.clearRetainingCapacity();
    self.row = 0;
    self.col = 0;
    self.goal_column = null;
    self.scroll_row = 0;
    self.scroll_column = 0;
}

pub fn save(self: *Editor, io: std.Io) !void {
    const path = self.path orelse return error.NoFileName;
    try file_save.save(io, self.allocator, path, self.rope);
    self.modified = false;
}

pub fn displayName(self: Editor) []const u8 {
    return self.path orelse "[new file]";
}

/// The first line ending in the file decides; files without one use LF.
fn detectLineEnding(rope: Rope) LineEnding {
    if (rope.lineCount() < 2) return .lf;
    const newline = rope.lineEnd(0);
    if (newline > 0 and rope.byteAt(newline - 1) == '\r') return .crlf;
    return .lf;
}

/// Makefiles require tabs. Otherwise the more common of tab- and
/// space-indented lines among the first lines of the file wins; spaces when
/// there is no indentation at all.
fn detectIndent(rope: Rope, path: []const u8) Indent {
    const basename = std.fs.path.basename(path);
    const makefile_names = [_][]const u8{ "Makefile", "makefile", "GNUmakefile" };
    for (makefile_names) |makefile_name| {
        if (std.mem.eql(u8, basename, makefile_name)) return .tabs;
    }
    if (std.mem.endsWith(u8, basename, ".mk")) return .tabs;

    var tab_lines: usize = 0;
    var space_lines: usize = 0;
    const rows = @min(rope.lineCount(), 1000);
    for (0..rows) |row| {
        const start = rope.lineStart(row);
        if (start >= rope.len()) break;
        switch (rope.byteAt(start)) {
            '\t' => tab_lines += 1,
            ' ' => space_lines += 1,
            else => {},
        }
    }
    return if (tab_lines > space_lines) .tabs else .spaces;
}

/// Keys and their behavior follow LiteIDE's LiteEditorWidgetBase
/// (keyPressEvent) and the line actions it registers in liteeditor.cpp.
pub fn handleKey(self: *Editor, key: Key) !void {
    const up_keys = [_]u21{ Key.up, Key.kp_up };
    const down_keys = [_]u21{ Key.down, Key.kp_down };
    const enter_keys = [_]u21{ Key.enter, Key.kp_enter };
    const ctrl: Key.Modifiers = .{ .ctrl = true };
    const ctrl_shift: Key.Modifiers = .{ .ctrl = true, .shift = true };
    const ctrl_alt: Key.Modifiers = .{ .ctrl = true, .alt = true };

    if (key.matchesAny(&up_keys, ctrl)) return self.scrollBy(-1);
    if (key.matchesAny(&down_keys, ctrl)) return self.scrollBy(1);
    if (key.matchesAny(&.{ Key.page_up, Key.kp_page_up }, ctrl)) return self.scrollBy(-@as(isize, @intCast(self.view_height)));
    if (key.matchesAny(&.{ Key.page_down, Key.kp_page_down }, ctrl)) return self.scrollBy(@intCast(self.view_height));
    self.follow_cursor = true;

    if (key.matchesAny(&up_keys, ctrl_shift)) return self.moveLine(.up);
    if (key.matchesAny(&down_keys, ctrl_shift)) return self.moveLine(.down);
    if (key.matchesAny(&up_keys, ctrl_alt)) return self.copyLine(.up);
    if (key.matchesAny(&down_keys, ctrl_alt)) return self.copyLine(.down);
    if (key.matches('k', ctrl_shift)) return self.deleteLine();
    if (key.matches('d', ctrl_shift)) return self.duplicateLine();
    if (key.matches('j', ctrl)) return self.joinLines();
    if (key.matches('e', ctrl)) return self.gotoMatchBrace();
    // Legacy terminals send Ctrl+/ as 0x1f.
    if (key.matches('/', ctrl) or (key.codepoint == 0x1f and key.mods.eql(.{}))) return self.toggleComment();
    if (key.matchesAny(&enter_keys, ctrl)) return self.insertLineAfter();
    if (key.matchesAny(&enter_keys, ctrl_shift)) return self.insertLineBefore();

    if (key.matchesAny(&.{ Key.left, Key.kp_left }, .{})) return self.moveLeft();
    if (key.matchesAny(&.{ Key.right, Key.kp_right }, .{})) return self.moveRight();
    if (key.matchesAny(&up_keys, .{})) return self.moveUp(1);
    if (key.matchesAny(&down_keys, .{})) return self.moveDown(1);
    if (key.matchesAny(&.{ Key.page_up, Key.kp_page_up }, .{})) return self.moveUp(self.view_height);
    if (key.matchesAny(&.{ Key.page_down, Key.kp_page_down }, .{})) return self.moveDown(self.view_height);
    if (key.matchesAny(&.{ Key.home, Key.kp_home }, .{})) return self.moveHome();
    if (key.matchesAny(&.{ Key.end, Key.kp_end }, .{})) return self.moveToLineEnd();

    if (key.matchesAny(&enter_keys, .{}) or key.matchesAny(&enter_keys, .{ .shift = true })) {
        return self.insertNewline();
    }
    if (key.matches(Key.backspace, .{})) {
        // LiteIDE unindents when the character before the cursor is a space.
        if (self.col > 0 and (try self.loadLine(self.row))[self.col - 1] == ' ') return self.unindent();
        return self.deleteBackward();
    }
    if (key.matches(Key.backspace, .{ .shift = true })) return self.deleteBackward();
    if (key.matchesAny(&.{ Key.delete, Key.kp_delete }, .{})) return self.deleteForward();
    if (key.matches(Key.tab, .{})) return self.insertIndent();
    if (key.matches(Key.tab, .{ .shift = true })) return self.unindent();

    if (key.text) |text| {
        // Ctrl+Alt with text is AltGr on some systems, so it types.
        const shortcut = key.mods.ctrl != key.mods.alt;
        if (!shortcut and isPrintable(text)) return self.insertText(text);
    }
}

fn isPrintable(text: []const u8) bool {
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return text.len > 0;
}

/// Inserts pasted text at the cursor exactly as given, apart from converting
/// its line endings to the buffer's.
pub fn paste(self: *Editor, text: []const u8) !void {
    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(self.allocator);

    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const byte = text[i];
        if (byte == '\r' or byte == '\n') {
            if (byte == '\r' and i + 1 < text.len and text[i + 1] == '\n') i += 1;
            try normalized.appendSlice(self.allocator, self.line_ending.bytes());
        } else {
            try normalized.append(self.allocator, byte);
        }
    }
    if (normalized.items.len == 0) return;
    self.follow_cursor = true;

    try self.insertAt(self.row, self.cursorOffset(), normalized.items);

    const inserted = normalized.items;
    if (std.mem.lastIndexOfScalar(u8, inserted, '\n')) |last_newline| {
        self.row += std.mem.countScalar(u8, inserted, '\n');
        self.col = inserted.len - last_newline - 1;
    } else {
        self.col += inserted.len;
    }
    self.modified = true;
    self.goal_column = null;
}

/// Moves the cursor to a 0-based line and byte column, clamped to the text
/// and snapped to the start of the unit containing the column, and scrolls so
/// the line is in the middle of the view.
pub fn goTo(self: *Editor, row: usize, byte_column: usize) !void {
    self.row = @min(row, self.rope.lineCount() - 1);
    const line = try self.loadLine(self.row);
    self.col = if (byte_column >= line.len) line.len else text_layout.prevBoundary(line, byte_column + 1);
    self.goal_column = null;
    self.scroll_row = self.row -| self.view_height / 2;
    self.follow_cursor = true;
}

fn moveLeft(self: *Editor) !void {
    if (self.col > 0) {
        const line = try self.loadLine(self.row);
        self.col = text_layout.prevBoundary(line, self.col);
    } else if (self.row > 0) {
        self.row -= 1;
        self.col = self.contentLength(self.row);
    }
    self.goal_column = null;
}

fn moveRight(self: *Editor) !void {
    if (self.col < self.contentLength(self.row)) {
        const line = try self.loadLine(self.row);
        self.col = text_layout.nextBoundary(line, self.col);
    } else if (self.row + 1 < self.rope.lineCount()) {
        self.row += 1;
        self.col = 0;
    }
    self.goal_column = null;
}

fn moveUp(self: *Editor, lines: usize) !void {
    try self.moveToRow(self.row -| lines);
}

fn moveDown(self: *Editor, lines: usize) !void {
    try self.moveToRow(@min(self.row + lines, self.rope.lineCount() - 1));
}

fn moveToRow(self: *Editor, new_row: usize) !void {
    if (self.goal_column == null) self.goal_column = try self.cursorColumn();
    self.row = new_row;
    const line = try self.loadLine(new_row);
    self.col = text_layout.indexAtColumn(line, self.goal_column.?, self.width_method);
}

fn moveToLineStart(self: *Editor) void {
    self.col = 0;
    self.goal_column = null;
}

/// LiteIDE's handleHomeKey: to the first non-blank character, or to the start
/// of the line when the cursor is already there or inside the indentation.
fn moveHome(self: *Editor) !void {
    const line = try self.loadLine(self.row);
    var first: usize = 0;
    while (first < line.len and (line[first] == ' ' or line[first] == '\t')) first += 1;
    self.col = if (self.col > 0 and self.col <= first) 0 else first;
    self.goal_column = null;
}

fn scrollBy(self: *Editor, delta: isize) void {
    const max_scroll = self.rope.lineCount() -| self.view_height;
    const target: isize = @as(isize, @intCast(self.scroll_row)) + delta;
    self.scroll_row = @min(max_scroll, @as(usize, @intCast(@max(0, target))));
    self.follow_cursor = false;
}

fn moveToLineEnd(self: *Editor) void {
    self.col = self.contentLength(self.row);
    self.goal_column = null;
}

/// Inserts text without line breaks at the cursor.
/// All text changes go through `insertAt` and `deleteRange`; `row` is the
/// line containing `offset` / `start`.
fn insertAt(self: *Editor, row: usize, offset: usize, text: []const u8) !void {
    try self.rope.insert(offset, text);
    self.invalidateHighlight(row);
}

fn deleteRange(self: *Editor, row: usize, start: usize, end: usize) !void {
    try self.rope.delete(start, end);
    self.invalidateHighlight(row);
}

fn invalidateHighlight(self: *Editor, row: usize) void {
    self.line_states.shrinkRetainingCapacity(@min(self.line_states.items.len, row));
}

fn insertText(self: *Editor, text: []const u8) !void {
    try self.insertAt(self.row, self.cursorOffset(), text);
    self.col += text.len;
    self.modified = true;
    self.goal_column = null;
}

/// LiteIDE's tabText(n): n tabs, or n * tab_width spaces.
fn appendTabText(self: *Editor, out: *std.ArrayList(u8), n: usize) !void {
    switch (self.indent) {
        .tabs => try out.appendNTimes(self.allocator, '\t', n),
        .spaces => try out.appendNTimes(self.allocator, ' ', n * text_layout.tab_width),
    }
}

/// Tab inserts one indentation unit at the cursor, wherever it is.
fn insertIndent(self: *Editor) !void {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(self.allocator);
    try self.appendTabText(&text, 1);
    try self.insertText(text.items);
}

/// LiteIDE's indentCursor(false), used by Shift+Tab and by Backspace after a
/// space: removes a tab, a full indentation unit of spaces, or one space.
fn unindent(self: *Editor) !void {
    if (self.col == 0) return;
    const line = try self.loadLine(self.row);
    const before = line[0..self.col];
    const tab_width = text_layout.tab_width;
    const count: usize = if (before[before.len - 1] == '\t')
        1
    else if (self.indent == .spaces and before.len >= tab_width and
        std.mem.allEqual(u8, before[before.len - tab_width ..], ' '))
        tab_width
    else if (before[before.len - 1] == ' ')
        1
    else
        return;
    const line_start = self.rope.lineStart(self.row);
    try self.deleteRange(self.row, line_start + self.col - count, line_start + self.col);
    self.col -= count;
    self.markModified();
}

/// LiteIDE's indentEnter: the new line gets the indentation before the
/// cursor (rounded down to whole units), one more unit after a line ending
/// in '{' or '(', and Enter between "{}" or "()" opens an indented empty line.
fn insertNewline(self: *Editor) !void {
    const line = try self.loadLine(self.row);
    const pos = self.col;
    var tabs: usize = 0;
    var spaces: usize = 0;
    for (line[0..pos]) |c| {
        if (!std.ascii.isWhitespace(c)) break;
        if (c == ' ') spaces += 1 else if (c == '\t') tabs += 1;
    }
    const units = tabs + spaces / text_layout.tab_width;

    var indent: std.ArrayList(u8) = .empty;
    defer indent.deinit(self.allocator);
    if (tabs == 0) {
        try indent.appendNTimes(self.allocator, ' ', units * text_layout.tab_width);
    } else {
        try self.appendTabText(&indent, units);
    }

    var extra: std.ArrayList(u8) = .empty;
    defer extra.deinit(self.allocator);
    var split_pair = false;
    if (line.len > 0) {
        if (pos >= line.len) {
            const last = line[line.len - 1];
            if (last == '{' or last == '(') try self.appendTabText(&extra, 1);
        } else if (pos >= 1) {
            const l = line[pos - 1];
            const r = line[pos];
            split_pair = (l == '{' and r == '}') or (l == '(' and r == ')');
        }
    }

    const eol = self.line_ending.bytes();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(self.allocator);
    try text.appendSlice(self.allocator, eol);
    try text.appendSlice(self.allocator, indent.items);
    if (split_pair) {
        try self.appendTabText(&text, 1);
        const col = text.items.len - eol.len;
        try text.appendSlice(self.allocator, eol);
        try text.appendSlice(self.allocator, indent.items);
        try self.insertAt(self.row, self.cursorOffset(), text.items);
        self.row += 1;
        self.col = col;
    } else {
        try text.appendSlice(self.allocator, extra.items);
        try self.insertAt(self.row, self.cursorOffset(), text.items);
        self.row += 1;
        self.col = text.items.len - eol.len;
    }
    self.markModified();
}

/// Ctrl+Enter: a new line after the current one, indented as by Enter at the
/// end of the line.
fn insertLineAfter(self: *Editor) !void {
    self.col = self.contentLength(self.row);
    try self.insertNewline();
}

/// Ctrl+Shift+Enter: a new line before the current one. LiteIDE does this by
/// pressing Enter at the end of the previous line; on the first line that
/// would insert after it, so an empty first line is inserted instead.
fn insertLineBefore(self: *Editor) !void {
    if (self.row > 0) {
        self.row -= 1;
        self.col = self.contentLength(self.row);
        return self.insertNewline();
    }
    try self.insertAt(0, 0, self.line_ending.bytes());
    self.col = 0;
    self.markModified();
}

fn markModified(self: *Editor) void {
    self.modified = true;
    self.goal_column = null;
}

/// A copy of line `row` without its line ending; the caller frees it.
fn dupeLine(self: *Editor, row: usize) ![]u8 {
    return self.allocator.dupe(u8, try self.loadLine(row));
}

/// Ctrl+Shift+K. The line and its line ending are removed; on the last line
/// the preceding line ending goes instead and the cursor ends there.
fn deleteLine(self: *Editor) !void {
    if (self.row + 1 < self.rope.lineCount()) {
        try self.deleteRange(self.row, self.rope.lineStart(self.row), self.rope.lineStart(self.row + 1));
        self.col = 0;
    } else if (self.row > 0) {
        try self.deleteRange(self.row - 1, self.contentEnd(self.row - 1), self.rope.len());
        self.row -= 1;
        self.col = self.contentLength(self.row);
    } else {
        if (self.rope.len() == 0) return;
        try self.deleteRange(0, 0, self.rope.len());
        self.col = 0;
    }
    self.markModified();
}

/// Ctrl+Shift+D: a copy of the line below it; the cursor moves to the copy
/// at the same column.
fn duplicateLine(self: *Editor) !void {
    const content = try self.dupeLine(self.row);
    defer self.allocator.free(content);
    const text = try std.mem.concat(self.allocator, u8, &.{ self.line_ending.bytes(), content });
    defer self.allocator.free(text);
    try self.insertAt(self.row, self.contentEnd(self.row), text);
    self.row += 1;
    self.markModified();
}

const Direction = enum { up, down };

/// Ctrl+Alt+Up/Down: a copy of the line above or below it; the cursor ends
/// at the end of the copy.
fn copyLine(self: *Editor, direction: Direction) !void {
    const content = try self.dupeLine(self.row);
    defer self.allocator.free(content);
    const eol = self.line_ending.bytes();
    switch (direction) {
        .up => {
            const text = try std.mem.concat(self.allocator, u8, &.{ content, eol });
            defer self.allocator.free(text);
            try self.insertAt(self.row, self.rope.lineStart(self.row), text);
        },
        .down => {
            const text = try std.mem.concat(self.allocator, u8, &.{ eol, content });
            defer self.allocator.free(text);
            try self.insertAt(self.row, self.contentEnd(self.row), text);
            self.row += 1;
        },
    }
    self.col = content.len;
    self.markModified();
}

/// Ctrl+Shift+Up/Down: swaps the line with its neighbor; the cursor goes to
/// the start of the moved line.
fn moveLine(self: *Editor, direction: Direction) !void {
    const first = switch (direction) {
        .up => if (self.row == 0) return else self.row - 1,
        .down => if (self.row + 1 >= self.rope.lineCount()) return else self.row,
    };
    const upper = try self.dupeLine(first);
    defer self.allocator.free(upper);
    const lower = try self.dupeLine(first + 1);
    defer self.allocator.free(lower);

    var separator: std.ArrayList(u8) = .empty;
    defer separator.deinit(self.allocator);
    try self.rope.appendRange(self.allocator, self.contentEnd(first), self.rope.lineStart(first + 1), &separator);

    const text = try std.mem.concat(self.allocator, u8, &.{ lower, separator.items, upper });
    defer self.allocator.free(text);
    const start = self.rope.lineStart(first);
    try self.deleteRange(first, start, self.contentEnd(first + 1));
    try self.insertAt(first, start, text);
    self.row = if (direction == .up) first else first + 1;
    self.col = 0;
    self.markModified();
}

/// Ctrl+J: appends the next line, its indentation replaced by one space.
fn joinLines(self: *Editor) !void {
    if (self.row + 1 >= self.rope.lineCount()) return;
    const next = try self.dupeLine(self.row + 1);
    defer self.allocator.free(next);
    const rest = std.mem.trimStart(u8, next, &std.ascii.whitespace);
    const text = try std.mem.concat(self.allocator, u8, &.{ " ", rest });
    defer self.allocator.free(text);

    const end = self.contentEnd(self.row);
    try self.deleteRange(self.row, end, self.contentEnd(self.row + 1));
    try self.insertAt(self.row, end, text);
    self.col = self.contentLength(self.row);
    self.markModified();
}

/// Ctrl+/: LiteIDE's unCommentSelection for the cursor line. Zig comments
/// go after the indentation with a space, as LiteIDE does for Go; C and C++
/// comments go at the start of the line, as in its Kate definitions.
fn toggleComment(self: *Editor) !void {
    const after_indent, const add_space = switch (self.language) {
        .plain => return,
        .zig => .{ true, true },
        .c, .cpp => .{ false, false },
    };
    const marker = "//";
    const line = try self.dupeLine(self.row);
    defer self.allocator.free(line);
    if (line.len == 0) return;
    const line_start = self.rope.lineStart(self.row);

    var first: usize = 0;
    while (first < line.len and std.ascii.isWhitespace(line[first])) first += 1;
    if (first == line.len) return;

    if (std.mem.startsWith(u8, line[first..], marker)) {
        var count = marker.len;
        if (add_space and first + count < line.len and line[first + count] == ' ') count += 1;
        try self.deleteRange(self.row, line_start + first, line_start + first + count);
        if (self.col >= first + count) {
            self.col -= count;
        } else if (self.col > first) {
            self.col = first;
        }
    } else {
        const at = if (after_indent) first else 0;
        const text = if (add_space) marker ++ " " else marker;
        try self.insertAt(self.row, line_start + at, text);
        if (self.col >= at) self.col += text.len;
    }
    self.markModified();
}

/// Ctrl+E: LiteIDE's gotoMatchBrace. With a bracket right after (or else
/// right before) the cursor, jumps past its partner when it matches.
/// Brackets in strings and comments are ignored; all kinds of bracket count
/// for nesting, and a partner of the wrong kind is a mismatch.
fn gotoMatchBrace(self: *Editor) !void {
    var brackets: std.ArrayList(syntax.Bracket) = .empty;
    defer brackets.deinit(self.allocator);
    var state = try self.lineBrackets(self.row, &brackets);

    var start: ?syntax.Bracket = null;
    var start_is_left = false;
    var index = brackets.items.len;
    while (index > 0) {
        index -= 1;
        const b = brackets.items[index];
        if (b.index == self.col or b.index + 1 == self.col) {
            start = b;
            start_is_left = b.index == self.col;
            break;
        }
    }
    const origin = start orelse return;

    var depth: usize = 0;
    var row = self.row;
    if (origin.isOpen()) {
        var i = index + 1;
        while (true) {
            while (i < brackets.items.len) : (i += 1) {
                const b = brackets.items[i];
                if (b.isOpen()) {
                    depth += 1;
                } else if (depth > 0) {
                    depth -= 1;
                } else {
                    if (!syntax.Bracket.closes(origin.char, b.char)) return;
                    return self.jumpTo(row, if (start_is_left) b.index + 1 else b.index);
                }
            }
            row += 1;
            if (row >= self.rope.lineCount()) return;
            brackets.clearRetainingCapacity();
            state = try self.lexBrackets(row, state, &brackets);
            i = 0;
        }
    } else {
        var i = index;
        while (true) {
            while (i > 0) {
                i -= 1;
                const b = brackets.items[i];
                if (!b.isOpen()) {
                    depth += 1;
                } else if (depth > 0) {
                    depth -= 1;
                } else {
                    if (!syntax.Bracket.closes(b.char, origin.char)) return;
                    return self.jumpTo(row, if (start_is_left) b.index + 1 else b.index);
                }
            }
            if (row == 0) return;
            row -= 1;
            brackets.clearRetainingCapacity();
            _ = try self.lineBrackets(row, &brackets);
            i = brackets.items.len;
        }
    }
}

fn jumpTo(self: *Editor, row: usize, col: usize) void {
    self.row = row;
    self.col = col;
    self.goal_column = null;
}

fn lineBrackets(self: *Editor, row: usize, out: *std.ArrayList(syntax.Bracket)) !syntax.State {
    return self.lexBrackets(row, try self.lineStartState(row), out);
}

fn lexBrackets(self: *Editor, row: usize, state: syntax.State, out: *std.ArrayList(syntax.Bracket)) !syntax.State {
    self.highlight_buffer.clearRetainingCapacity();
    try self.rope.appendRange(self.allocator, self.rope.lineStart(row), self.contentEnd(row), &self.highlight_buffer);
    self.spans.clearRetainingCapacity();
    return syntax.lexLine(self.allocator, self.language, self.highlight_buffer.items, state, &self.spans, out);
}

fn deleteBackward(self: *Editor) !void {
    const line_start = self.rope.lineStart(self.row);
    if (self.col > 0) {
        const line = try self.loadLine(self.row);
        const unit_start = text_layout.prevBoundary(line, self.col);
        try self.deleteRange(self.row, line_start + unit_start, line_start + self.col);
        self.col = unit_start;
    } else if (self.row > 0) {
        // Join with the previous line by deleting its line ending.
        const previous_length = self.contentLength(self.row - 1);
        try self.deleteRange(self.row - 1, self.contentEnd(self.row - 1), line_start);
        self.row -= 1;
        self.col = previous_length;
    } else {
        return;
    }
    self.modified = true;
    self.goal_column = null;
}

fn deleteForward(self: *Editor) !void {
    const offset = self.cursorOffset();
    if (self.col < self.contentLength(self.row)) {
        const line = try self.loadLine(self.row);
        const unit_end = text_layout.nextBoundary(line, self.col);
        try self.deleteRange(self.row, offset, offset + (unit_end - self.col));
    } else if (self.row + 1 < self.rope.lineCount()) {
        // Join with the next line by deleting this line's ending.
        try self.deleteRange(self.row, offset, self.rope.lineStart(self.row + 1));
    } else {
        return;
    }
    self.modified = true;
    self.goal_column = null;
}

fn cursorOffset(self: Editor) usize {
    return self.rope.lineStart(self.row) + self.col;
}

/// Offset where the content of line `row` ends: before "\r\n", "\n", or at
/// the end of the document.
fn contentEnd(self: Editor, row: usize) usize {
    const end = self.rope.lineEnd(row);
    const is_last = row + 1 == self.rope.lineCount();
    if (!is_last and end > self.rope.lineStart(row) and self.rope.byteAt(end - 1) == '\r') return end - 1;
    return end;
}

fn contentLength(self: Editor, row: usize) usize {
    return self.contentEnd(row) - self.rope.lineStart(row);
}

/// Copies the content of line `row` into `line_buffer`; valid until the next
/// call.
fn loadLine(self: *Editor, row: usize) ![]const u8 {
    self.line_buffer.clearRetainingCapacity();
    try self.rope.appendRange(self.allocator, self.rope.lineStart(row), self.contentEnd(row), &self.line_buffer);
    return self.line_buffer.items;
}

pub fn cursorColumn(self: *Editor) !usize {
    const line = try self.loadLine(self.row);
    return text_layout.columnOf(line, self.col, self.width_method);
}

/// `arena` must stay alive until the frame is rendered: libvaxis keeps
/// pointers to the text of each cell.
pub fn draw(self: *Editor, win: vaxis.Window, arena: Allocator, theme: Theme, focused: bool) !void {
    const line_count = self.rope.lineCount();
    const gutter_width: u16 = @intCast(countDigits(line_count) + 1);
    if (win.width <= gutter_width or win.height == 0) return;
    const text_width = win.width - gutter_width;
    self.view_height = win.height;

    const cursor_line = try self.loadLine(self.row);
    const cursor_column = text_layout.columnOf(cursor_line, self.col, self.width_method);
    const cursor_width = text_layout.widthAt(cursor_line, self.col, self.width_method);
    if (self.follow_cursor) self.scrollToShowCursor(cursor_column, cursor_width, win.height, text_width);

    var state = try self.lineStartState(self.scroll_row);
    var screen_row: u16 = 0;
    while (screen_row < win.height) : (screen_row += 1) {
        const row = self.scroll_row + screen_row;
        if (row >= line_count) break;

        const number = try std.fmt.allocPrint(arena, "{d}", .{row + 1});
        _ = win.printSegment(.{ .text = number, .style = theme.line_number }, .{
            .row_offset = screen_row,
            .col_offset = gutter_width - 1 - @as(u16, @intCast(number.len)),
            .wrap = .none,
        });

        var line: std.ArrayList(u8) = .empty;
        try self.rope.appendRange(arena, self.rope.lineStart(row), self.contentEnd(row), &line);
        self.spans.clearRetainingCapacity();
        state = try syntax.highlightLine(self.allocator, self.language, line.items, state, &self.spans);
        if (self.language.hasMultilineState() and self.line_states.items.len == row) {
            try self.line_states.append(self.allocator, state);
        }
        const text_win = win.child(.{ .x_off = gutter_width, .y_off = screen_row, .height = 1 });
        drawLine(text_win, line.items, self.spans.items, self.scroll_column, self.width_method, theme);
    }

    const cursor_visible = self.row >= self.scroll_row and self.row < self.scroll_row + win.height and
        cursor_column >= self.scroll_column and cursor_column < self.scroll_column + text_width;
    if (focused and cursor_visible) {
        win.showCursor(
            gutter_width + @as(u16, @intCast(cursor_column - self.scroll_column)),
            @intCast(self.row - self.scroll_row),
        );
    }
}

/// The highlighter state at the start of line `row`, lexing forward from the
/// last known line state if needed.
fn lineStartState(self: *Editor, row: usize) !syntax.State {
    if (row == 0 or !self.language.hasMultilineState()) return .normal;
    while (self.line_states.items.len < row) {
        const known = self.line_states.items.len;
        const state: syntax.State = if (known == 0) .normal else self.line_states.items[known - 1];
        self.highlight_buffer.clearRetainingCapacity();
        try self.rope.appendRange(self.allocator, self.rope.lineStart(known), self.contentEnd(known), &self.highlight_buffer);
        self.spans.clearRetainingCapacity();
        const next = try syntax.highlightLine(self.allocator, self.language, self.highlight_buffer.items, state, &self.spans);
        try self.line_states.append(self.allocator, next);
    }
    return self.line_states.items[row - 1];
}

fn scrollToShowCursor(self: *Editor, cursor_column: usize, cursor_width: usize, height: usize, width: usize) void {
    if (self.row < self.scroll_row) self.scroll_row = self.row;
    if (self.row >= self.scroll_row + height) self.scroll_row = self.row - height + 1;
    if (cursor_column < self.scroll_column) self.scroll_column = cursor_column;
    if (cursor_column + cursor_width > self.scroll_column + width) {
        self.scroll_column = (cursor_column + cursor_width) -| width;
    }
}

/// Draws one line into a one-row window, skipping the first `scroll_column`
/// columns. Units cut by the left or right edge are drawn as spaces.
/// `spans` must be sorted and non-overlapping.
fn drawLine(win: vaxis.Window, line: []const u8, spans: []const syntax.Span, scroll_column: usize, method: text_layout.WidthMethod, theme: Theme) void {
    var column: usize = 0;
    var span_index: usize = 0;
    var units = text_layout.UnitIterator.init(line);
    while (units.next()) |unit| {
        const width = unit.width(line, column, method);
        defer column += width;

        while (span_index < spans.len and spans[span_index].end <= unit.start) span_index += 1;
        const style: vaxis.Style = if (span_index < spans.len and spans[span_index].start <= unit.start)
            theme.syntax.get(spans[span_index].category)
        else
            .{};

        if (column + width <= scroll_column) continue;
        if (column >= scroll_column + win.width) return;

        const x = column -| scroll_column;
        const fully_visible = column >= scroll_column and column + width <= scroll_column + win.width;

        switch (unit.kind) {
            .grapheme => {
                if (fully_visible) {
                    win.writeCell(@intCast(x), 0, .{ .char = .{ .grapheme = unit.bytes(line), .width = @intCast(width) }, .style = style });
                } else {
                    fillSpaces(win, column, width, scroll_column, style);
                }
            },
            .tab => fillSpaces(win, column, width, scroll_column, style),
            .control => drawAscii(win, text_layout.controlText(line[unit.start]), column, scroll_column, theme.special_char),
            .invalid => drawAscii(win, text_layout.invalidText(line[unit.start]), column, scroll_column, theme.special_char),
        }
    }
}

fn fillSpaces(win: vaxis.Window, column: usize, width: usize, scroll_column: usize, style: vaxis.Style) void {
    for (column..column + width) |c| {
        if (c < scroll_column) continue;
        const x = c - scroll_column;
        if (x >= win.width) return;
        win.writeCell(@intCast(x), 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    }
}

/// Draws an ASCII placeholder such as "^M" one character per cell.
fn drawAscii(win: vaxis.Window, text: []const u8, column: usize, scroll_column: usize, style: vaxis.Style) void {
    for (text, 0..) |*char, i| {
        const c = column + i;
        if (c < scroll_column) continue;
        const x = c - scroll_column;
        if (x >= win.width) return;
        win.writeCell(@intCast(x), 0, .{ .char = .{ .grapheme = char[0..1], .width = 1 }, .style = style });
    }
}

fn countDigits(n: usize) usize {
    var digits: usize = 1;
    var rest = n;
    while (rest >= 10) : (rest /= 10) digits += 1;
    return digits;
}

const testing = std.testing;

fn expectText(editor: *Editor, expected: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try editor.rope.appendRange(testing.allocator, 0, editor.rope.len(), &out);
    try testing.expectEqualStrings(expected, out.items);
}

fn editorWithText(text: []const u8) !Editor {
    var editor = try Editor.init(testing.allocator);
    errdefer editor.deinit();
    try editor.rope.insert(0, text);
    editor.line_ending = detectLineEnding(editor.rope);
    editor.width_method = .unicode;
    return editor;
}

test "typing, newline with auto-indent, and backspace" {
    var editor = try editorWithText("");
    defer editor.deinit();
    try editor.insertText("    x = 1;");
    try editor.insertNewline();
    try editor.insertText("y();");
    try expectText(&editor, "    x = 1;\n    y();");
    try testing.expectEqual(@as(usize, 1), editor.row);
    try testing.expectEqual(@as(usize, 8), editor.col);

    for (0..9) |_| try editor.deleteBackward();
    try expectText(&editor, "    x = 1;");
    try testing.expectEqual(@as(usize, 0), editor.row);
}

fn press(editor: *Editor, codepoint: u21, mods: Key.Modifiers) !void {
    try editor.handleKey(.{ .codepoint = codepoint, .mods = mods });
}

fn expectCursor(editor: *Editor, row: usize, col: usize) !void {
    try testing.expectEqual(row, editor.row);
    try testing.expectEqual(col, editor.col);
}

test "enter: LiteIDE indentEnter" {
    // Extra unit after '{' or '(' at the end of the line.
    var editor = try editorWithText("    if (x) {");
    defer editor.deinit();
    editor.moveToLineEnd();
    try press(&editor, Key.enter, .{});
    try expectText(&editor, "    if (x) {\n        ");
    try expectCursor(&editor, 1, 8);

    // Between "{}" the closing brace goes to its own line.
    var pair = try editorWithText("\tf() {}");
    defer pair.deinit();
    pair.indent = .tabs;
    pair.col = 6;
    try press(&pair, Key.enter, .{});
    try expectText(&pair, "\tf() {\n\t\t\n\t}");
    try expectCursor(&pair, 1, 2);

    // Indentation is rounded down to whole units; only the part before the
    // cursor counts.
    var odd = try editorWithText("      ab");
    defer odd.deinit();
    odd.col = 7;
    try press(&odd, Key.enter, .{});
    try expectText(&odd, "      a\n    b");
}

test "home toggles between the first non-blank character and column 0" {
    var editor = try editorWithText("    abc");
    defer editor.deinit();
    editor.col = 6;
    try press(&editor, Key.home, .{});
    try testing.expectEqual(@as(usize, 4), editor.col);
    try press(&editor, Key.home, .{});
    try testing.expectEqual(@as(usize, 0), editor.col);
    try press(&editor, Key.home, .{});
    try testing.expectEqual(@as(usize, 4), editor.col);
    editor.col = 2;
    try press(&editor, Key.home, .{});
    try testing.expectEqual(@as(usize, 0), editor.col);
}

test "tab, shift+tab and backspace after spaces" {
    var editor = try editorWithText("ab");
    defer editor.deinit();
    editor.moveToLineEnd();
    try press(&editor, Key.tab, .{});
    try expectText(&editor, "ab    ");
    try press(&editor, Key.backspace, .{});
    try expectText(&editor, "ab");
    try editor.insertText("  ");
    try press(&editor, Key.backspace, .{});
    try expectText(&editor, "ab ");
    try press(&editor, Key.tab, .{ .shift = true });
    try expectText(&editor, "ab");
    try press(&editor, Key.tab, .{ .shift = true });
    try expectText(&editor, "ab");
    try press(&editor, Key.backspace, .{});
    try expectText(&editor, "a");
}

test "line commands" {
    var editor = try editorWithText("one\ntwo\nthree");
    defer editor.deinit();
    editor.row = 1;
    editor.col = 2;

    try press(&editor, 'd', .{ .ctrl = true, .shift = true });
    try expectText(&editor, "one\ntwo\ntwo\nthree");
    try expectCursor(&editor, 2, 2);

    try press(&editor, 'k', .{ .ctrl = true, .shift = true });
    try expectText(&editor, "one\ntwo\nthree");
    try expectCursor(&editor, 2, 0);

    try press(&editor, Key.up, .{ .ctrl = true, .shift = true });
    try expectText(&editor, "one\nthree\ntwo");
    try expectCursor(&editor, 1, 0);

    try press(&editor, Key.down, .{ .ctrl = true, .shift = true });
    try expectText(&editor, "one\ntwo\nthree");
    try expectCursor(&editor, 2, 0);

    try press(&editor, Key.up, .{ .ctrl = true, .alt = true });
    try expectText(&editor, "one\ntwo\nthree\nthree");
    try expectCursor(&editor, 2, 5);

    try press(&editor, Key.down, .{ .ctrl = true, .alt = true });
    try expectText(&editor, "one\ntwo\nthree\nthree\nthree");
    try expectCursor(&editor, 3, 5);

    // Deleting the last line removes the preceding line ending.
    editor.row = 4;
    try press(&editor, 'k', .{ .ctrl = true, .shift = true });
    try expectText(&editor, "one\ntwo\nthree\nthree");
    try expectCursor(&editor, 3, 5);
}

test "ctrl+enter, ctrl+shift+enter and ctrl+j" {
    var editor = try editorWithText("  a(\n      b");
    defer editor.deinit();
    try press(&editor, Key.enter, .{ .ctrl = true });
    try expectText(&editor, "  a(\n    \n      b");
    try expectCursor(&editor, 1, 4);

    try press(&editor, 'j', .{ .ctrl = true });
    try expectText(&editor, "  a(\n     b");
    try press(&editor, Key.up, .{});
    try press(&editor, 'j', .{ .ctrl = true });
    try expectText(&editor, "  a( b");
    try expectCursor(&editor, 0, 6);

    try press(&editor, Key.enter, .{ .ctrl = true, .shift = true });
    try expectText(&editor, "\n  a( b");
    try expectCursor(&editor, 0, 0);
}

test "ctrl+/ toggles a line comment" {
    var editor = try editorWithText("    x = 1;");
    defer editor.deinit();
    editor.language = .zig;
    editor.col = 6;
    try press(&editor, '/', .{ .ctrl = true });
    try expectText(&editor, "    // x = 1;");
    try testing.expectEqual(@as(usize, 9), editor.col);
    try press(&editor, 0x1f, .{});
    try expectText(&editor, "    x = 1;");
    try testing.expectEqual(@as(usize, 6), editor.col);

    var c_editor = try editorWithText("  int x;");
    defer c_editor.deinit();
    c_editor.language = .c;
    try press(&c_editor, '/', .{ .ctrl = true });
    try expectText(&c_editor, "//  int x;");
    try press(&c_editor, '/', .{ .ctrl = true });
    try expectText(&c_editor, "  int x;");
}

test "ctrl+e jumps to the matching bracket, skipping strings and comments" {
    var editor = try editorWithText("f(a, \")\", g(b)) // )\n{\n  [x]\n}");
    defer editor.deinit();
    editor.language = .zig;
    editor.col = 1; // before '('
    try press(&editor, 'e', .{ .ctrl = true });
    try expectCursor(&editor, 0, 15); // after the matching ')'
    try press(&editor, 'e', .{ .ctrl = true });
    try expectCursor(&editor, 0, 1); // back before '('

    editor.row = 1;
    editor.col = 1; // after '{'
    try press(&editor, 'e', .{ .ctrl = true });
    try expectCursor(&editor, 3, 0); // before '}'

    // Mismatched kinds do not move the cursor.
    var bad = try editorWithText("(]");
    defer bad.deinit();
    bad.language = .zig;
    try press(&bad, 'e', .{ .ctrl = true });
    try expectCursor(&bad, 0, 0);
}

test "ctrl+up/down scroll without moving the cursor" {
    var editor = try editorWithText("a\nb\nc\nd\ne");
    defer editor.deinit();
    editor.view_height = 2;
    try press(&editor, Key.down, .{ .ctrl = true });
    try press(&editor, Key.down, .{ .ctrl = true });
    try testing.expectEqual(@as(usize, 2), editor.scroll_row);
    try expectCursor(&editor, 0, 0);
    try testing.expect(!editor.follow_cursor);
    for (0..5) |_| try press(&editor, Key.down, .{ .ctrl = true });
    try testing.expectEqual(@as(usize, 3), editor.scroll_row);
    try press(&editor, Key.right, .{});
    try testing.expect(editor.follow_cursor);
}

test "vertical movement keeps the goal column" {
    var editor = try editorWithText("long line here\nab\nanother long line");
    defer editor.deinit();
    editor.col = 10;
    try editor.moveDown(1);
    try testing.expectEqual(@as(usize, 2), editor.col);
    try editor.moveDown(1);
    try testing.expectEqual(@as(usize, 10), editor.col);
}

test "backspace removes a whole grapheme cluster" {
    var editor = try editorWithText("");
    defer editor.deinit();
    try editor.insertText("ae\u{301}");
    try editor.deleteBackward();
    try expectText(&editor, "a");
}

test "CRLF files: content excludes \\r, new lines use CRLF, joins remove both bytes" {
    var editor = try editorWithText("one\r\ntwo\r\n");
    defer editor.deinit();
    try testing.expectEqual(LineEnding.crlf, editor.line_ending);

    editor.moveToLineEnd();
    try testing.expectEqual(@as(usize, 3), editor.col);
    try editor.insertNewline();
    try expectText(&editor, "one\r\n\r\ntwo\r\n");

    try editor.deleteBackward();
    try expectText(&editor, "one\r\ntwo\r\n");
    try editor.deleteForward();
    try expectText(&editor, "onetwo\r\n");
}

test "paste inserts text verbatim with the buffer's line endings" {
    var editor = try editorWithText("    x\n");
    defer editor.deinit();
    editor.moveToLineEnd();
    try editor.paste("\n  a\r\n  b");
    try expectText(&editor, "    x\n  a\n  b\n");
    try testing.expectEqual(@as(usize, 2), editor.row);
    try testing.expectEqual(@as(usize, 3), editor.col);
}

test "indent detection" {
    var tabbed = try Rope.fromText(testing.allocator, "a:\n\tcmd\n\tcmd\n");
    defer tabbed.deinit();
    try testing.expectEqual(Indent.tabs, detectIndent(tabbed, "src/x.c"));

    var spaced = try Rope.fromText(testing.allocator, "fn f() {\n    x;\n}\n");
    defer spaced.deinit();
    try testing.expectEqual(Indent.spaces, detectIndent(spaced, "src/x.zig"));
    try testing.expectEqual(Indent.tabs, detectIndent(spaced, "sub/Makefile"));
}

test "tab inserts one indentation unit, as in LiteIDE" {
    var editor = try editorWithText("ab");
    defer editor.deinit();
    editor.moveToLineEnd();
    try editor.insertIndent();
    try expectText(&editor, "ab    ");
    editor.indent = .tabs;
    try editor.insertIndent();
    try expectText(&editor, "ab    \t");
}
