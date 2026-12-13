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
const Clipboard = @import("Clipboard.zig");
const UndoStack = @import("UndoStack.zig");
const search = @import("search.zig");
const Keymap = @import("Keymap.zig");
const Settings = @import("Settings.zig");
const mouse = @import("mouse.zig");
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
/// Whether the text differs from the saved file; follows `undo`.
modified: bool = false,
undo: UndoStack,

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
/// The selection runs from here to the cursor; null or equal to the cursor
/// means nothing is selected.
anchor: ?Pos = null,
/// Shared with the other panels; null in tests that do not need it.
clipboard: ?*Clipboard = null,
/// The keys of the editor's commands; set by the owner.
keymap: *const Keymap = &Keymap.default,
/// View > Options > Editor; set by the owner.
options: *const Settings.EditorOptions = &Settings.EditorOptions.default,
/// Set while the find panel is open: its matches are marked.
find_marks: ?*search.Finder = null,

scroll_row: usize = 0,
scroll_column: usize = 0,
view_height: usize = 1,
/// False after Ctrl+Up/Down or Ctrl+PgUp/PgDn scrolled the view away from
/// the cursor; any other key brings the cursor back into view.
follow_cursor: bool = true,

/// Overwrite mode (Insert): typed text replaces the character under the
/// cursor.
overwrite: bool = false,
/// The closing character the last key auto-inserted, right after the
/// cursor (LiteEditorWidgetBase::m_bLastBraces and m_lastBraceText). It
/// lasts until the next key.
last_brace: ?LastBrace = null,

/// The file as it was last loaded or saved (FileManager's file state).
disk: ?DiskState = null,
/// `last_brace` while the current key is handled, if the cursor is still
/// in front of the closing character.
brace_before_key: ?LastBrace = null,

/// LiteEditorWidgetBase's navigation state; see `takeNavigationState`.
nav_interesting: bool = false,
nav_last_line: ?usize = null,
nav_state: ViewState = .{},
/// The cursor `takeNavigationState` saw last.
nav_seen: ?Pos = null,

/// Scratch copy of one line, reused by the key handlers.
line_buffer: std.ArrayList(u8) = .empty,

language: syntax.Language = .plain,
/// `line_states.items[i]` is the highlighter state at the start of line
/// i + 1, known for a prefix of the file. Only kept for languages whose
/// constructs span lines; cut back whenever the text changes.
line_states: std.ArrayList(syntax.State) = .empty,
highlight_buffer: std.ArrayList(u8) = .empty,
spans: std.ArrayList(syntax.Span) = .empty,

/// Counts every change to the text; the document version the language
/// server sees.
version: i64 = 0,
/// Counts saves, so the owner can tell the language server.
saves: u64 = 0,
/// `saves` when the owner last checked whether a color scheme was saved.
scheme_saves_seen: u64 = 0,
/// The language server's view of this file; kept by App.
lsp: LspDocument = .{},
/// Highlighting from the language server, sorted by position; moved along
/// with edits until the server sends new tokens.
semantic_tokens: std.ArrayList(SemanticToken) = .empty,
/// The language server's diagnostics, sorted by row; rows follow
/// inserted and deleted lines until the server sends new ones.
diagnostics: std.ArrayList(Diagnostic) = .empty,
/// Scratch line for positions of recorded changes.
change_line: std.ArrayList(u8) = .empty,
/// Where the text area was drawn last, in screen cells, for popups.
text_area: ?struct { x: i17, y: i17, width: u16, height: u16 } = null,
/// The line number area's width in the last drawing.
gutter_width: u16 = 0,
/// What a drag with the left button extends, set by the press.
mouse_mode: MouseMode = .none,
/// The word or line the press selected, which a drag extends from.
mouse_anchor: Range = .{ .start = 0, .end = 0 },
mouse_dragged: bool = false,

/// A navigate mark of LiteIDE's: a line with an error or a warning.
pub const Diagnostic = struct {
    row: usize,
    /// LiteIDE marks severity 1 as an error and the rest as warnings.
    is_error: bool,
    /// Owned.
    message: []u8,
};

pub const SemanticToken = struct {
    row: usize,
    /// Byte columns in the line.
    start: usize,
    end: usize,
    category: syntax.Category,
};

/// A position as the language server counts it: the line, and the column
/// both in bytes and in UTF-16 units.
pub const LspPosition = struct {
    line: usize,
    byte: usize,
    utf16: usize,
};

/// A change to send to the language server: `text` replaced the range.
pub const TextChange = struct {
    start: LspPosition,
    end: LspPosition,
    /// Owned.
    text: []u8,
};

pub const LspDocument = struct {
    /// Set while the document is open on a server; owned.
    uri: ?[]u8 = null,
    /// The editor path the document was opened for; owned.
    path: ?[]u8 = null,
    server: u8 = 0,
    /// Changes since the server last heard of the text.
    changes: std.ArrayList(TextChange) = .empty,
    /// The text was replaced as a whole; send all of it.
    resync: bool = false,
    saves_sent: u64 = 0,
    /// A semantic token request is waiting for its answer.
    tokens_pending: bool = false,
    /// The tokens are out of date; ask again.
    tokens_wanted: bool = false,

    pub fn clearChanges(document: *LspDocument, allocator: Allocator) void {
        for (document.changes.items) |change| allocator.free(change.text);
        document.changes.clearRetainingCapacity();
    }

    pub fn deinit(document: *LspDocument, allocator: Allocator) void {
        document.clearChanges(allocator);
        document.changes.deinit(allocator);
        if (document.uri) |uri| allocator.free(uri);
        if (document.path) |path| allocator.free(path);
        document.* = .{};
    }
};

pub fn init(allocator: Allocator) Allocator.Error!Editor {
    return .{
        .allocator = allocator,
        .rope = try Rope.init(allocator),
        .undo = .init(allocator),
    };
}

pub fn deinit(self: *Editor) void {
    self.rope.deinit();
    self.undo.deinit();
    if (self.path) |path| self.allocator.free(path);
    self.line_buffer.deinit(self.allocator);
    self.line_states.deinit(self.allocator);
    self.highlight_buffer.deinit(self.allocator);
    self.spans.deinit(self.allocator);
    self.lsp.deinit(self.allocator);
    self.semantic_tokens.deinit(self.allocator);
    self.clearDiagnostics();
    self.diagnostics.deinit(self.allocator);
    self.change_line.deinit(self.allocator);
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
    self.undo.clear();
    self.line_ending = detectLineEnding(self.rope);
    self.indent = detectIndent(self.rope, path);
    self.language = syntax.languageForPath(path);
    self.line_states.clearRetainingCapacity();
    self.textReplaced();
    self.row = 0;
    self.col = 0;
    self.anchor = null;
    self.goal_column = null;
    self.scroll_row = 0;
    self.scroll_column = 0;
    self.nav_interesting = false;
    self.nav_last_line = null;
    self.nav_seen = null;
    self.disk = if (file.stat(io)) |stat| .{
        .mtime = stat.mtime.nanoseconds,
        .size = stat.size,
        .hash = hashRope(self.rope),
    } else |_| null;
}

/// FileManager::updateFileState: modification time, size and a hash of
/// the contents, to tell a real change on disk from a save.
pub const DiskState = struct {
    mtime: i96,
    size: u64,
    hash: u64,
};

pub fn hashRope(rope: Rope) u64 {
    var buffer: [4096]u8 = undefined;
    var hashing: std.Io.Writer.Hashing(std.hash.Wyhash) = .initHasher(.init(0), &buffer);
    // The hashing writer cannot fail.
    rope.writeTo(&hashing.writer) catch unreachable;
    hashing.writer.flush() catch unreachable;
    return hashing.hasher.final();
}

/// The hash `hashRope` gives for the file's contents.
pub fn hashFile(io: std.Io, path: []const u8) !u64 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    var hasher: std.hash.Wyhash = .init(0);
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return reader.err.?,
        };
        hasher.update(chunk);
        reader.interface.toss(chunk.len);
    }
    return hasher.final();
}

fn recordDiskState(self: *Editor, io: std.Io) void {
    const path = self.path orelse return;
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch {
        self.disk = null;
        return;
    };
    self.disk = .{ .mtime = stat.mtime.nanoseconds, .size = stat.size, .hash = hashRope(self.rope) };
}

/// LiteEditor::reload: the file's new contents replace the old as one undo
/// step (only the part that differs is edited), the cursor and scroll
/// position come back, and the text counts as unmodified.
pub fn reload(self: *Editor, io: std.Io) !void {
    const path = self.path orelse return error.NoFileName;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    var new_text: std.ArrayList(u8) = .empty;
    defer new_text.deinit(self.allocator);
    reader.interface.appendRemainingUnlimited(self.allocator, &new_text) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |e| return e,
    };
    var old_text: std.ArrayList(u8) = .empty;
    defer old_text.deinit(self.allocator);
    try self.rope.appendRange(self.allocator, 0, self.rope.len(), &old_text);

    const old = old_text.items;
    const new = new_text.items;
    var prefix: usize = 0;
    const shorter = @min(old.len, new.len);
    while (prefix < shorter and old[prefix] == new[prefix]) prefix += 1;
    var suffix: usize = 0;
    while (suffix < shorter - prefix and old[old.len - 1 - suffix] == new[new.len - 1 - suffix]) suffix += 1;

    const state = self.viewState();
    if (prefix != old.len or prefix != new.len) {
        self.anchor = null;
        self.beginAction();
        errdefer self.endAction() catch {};
        try self.deleteRange(prefix, old.len - suffix);
        try self.insertAt(prefix, new[prefix .. new.len - suffix]);
        self.setCursor(@min(self.cursorOffset(), self.rope.len()));
        try self.endAction();
        self.line_ending = detectLineEnding(self.rope);
        self.line_states.clearRetainingCapacity();
    }
    self.undo.markSaved();
    self.modified = false;
    try self.restoreViewState(state);
    self.recordDiskState(io);
}

pub fn save(self: *Editor, io: std.Io) !void {
    const path = self.path orelse return error.NoFileName;
    try file_save.save(io, self.allocator, path, self.rope);
    self.undo.markSaved();
    self.modified = false;
    self.saves += 1;
    self.recordDiskState(io);
}

/// Writes the text to `path` and makes it the editor's file; the language
/// follows the new name.
pub fn saveAs(self: *Editor, io: std.Io, path: []const u8) !void {
    const new_path = try self.allocator.dupe(u8, path);
    errdefer self.allocator.free(new_path);
    try file_save.save(io, self.allocator, new_path, self.rope);
    if (self.path) |old_path| self.allocator.free(old_path);
    self.path = new_path;
    self.language = syntax.languageForPath(new_path);
    self.line_states.clearRetainingCapacity();
    self.saves += 1;
    self.undo.markSaved();
    self.modified = false;
    self.recordDiskState(io);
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
/// (keyPressEvent), the line actions it registers in liteeditor.cpp, and the
/// QPlainTextEdit defaults it inherits. Each key is one undo step (see
/// UndoStack for how plain typing merges).
pub fn handleKey(self: *Editor, key: Key) !void {
    if (self.keymap.lookup(key, .editor)) |command| {
        // Code Complete belongs to the owner of the popup.
        if (command != .code_complete) return self.runCommand(command);
    }
    self.startKey();
    self.beginAction();
    self.dispatchKey(key) catch |err| {
        self.endAction() catch {};
        return err;
    };
    try self.endAction();
}

/// Any key ends the pair the previous key inserted.
fn startKey(self: *Editor) void {
    const brace = self.last_brace;
    self.last_brace = null;
    self.brace_before_key = if (brace) |b| (if (b.offset == self.cursorOffset()) b else null) else null;
}

/// Runs one of the editor's commands, as its key or menu item does.
pub fn runCommand(self: *Editor, command: Keymap.Command) !void {
    self.startKey();
    switch (command) {
        .undo => return self.undoRedo(.undo),
        .redo => return self.undoRedo(.redo),
        else => {},
    }
    self.beginAction();
    self.runEditCommand(command) catch |err| {
        self.endAction() catch {};
        return err;
    };
    try self.endAction();
}

fn runEditCommand(self: *Editor, command: Keymap.Command) !void {
    self.follow_cursor = true;
    switch (command) {
        .copy => try self.copy(),
        .cut => {
            self.undo.setMode(.plain);
            try self.cut();
        },
        .paste => try self.pasteClipboard(),
        .copy_line => try self.copyLineToClipboard(),
        .cut_line => try self.cutLine(),
        .select_all => self.selectAll(),
        .move_line_up => try self.moveLines(.up),
        .move_line_down => try self.moveLines(.down),
        .copy_line_up => try self.copyLines(.up),
        .copy_line_down => try self.copyLines(.down),
        .delete_line => try self.deleteLine(),
        .duplicate => try self.duplicate(),
        .join_lines => try self.joinLines(),
        .go_to_matching_brace => try self.gotoMatchBrace(),
        .toggle_comment => try self.toggleComment(),
        .insert_line_after => try self.insertLineAfter(),
        .insert_line_before => try self.insertLineBefore(),
        else => {},
    }
}

fn beginAction(self: *Editor) void {
    self.undo.begin(.cursor_block, self.cursorOffset());
}

fn endAction(self: *Editor) !void {
    self.undo.end() catch |err| {
        // The change is applied but could not be recorded; the history no
        // longer matches the text.
        self.undo.clear();
        self.undo.saved_state = null;
        self.modified = true;
        return err;
    };
    self.modified = self.undo.isModified();
}

fn undoRedo(self: *Editor, which: enum { undo, redo }) !void {
    const target: UndoStack.Target(*Editor) = .{ .context = self, .insert = replayInsert, .remove = replayRemove };
    const cursor = switch (which) {
        .undo => try self.undo.undo(*Editor, target),
        .redo => try self.undo.redo(*Editor, target),
    } orelse return;
    self.anchor = null;
    self.setCursor(cursor);
    self.follow_cursor = true;
    self.modified = self.undo.isModified();
}

fn replayInsert(self: *Editor, offset: usize, text: []const u8) Allocator.Error!void {
    const row = self.rope.lineOf(offset);
    const position = try self.lspPosition(offset);
    if (self.lsp.uri != null) try self.lsp.changes.ensureUnusedCapacity(self.allocator, 1);
    const owned: []u8 = if (self.lsp.uri != null) try self.allocator.dupe(u8, text) else &.{};
    errdefer self.allocator.free(owned);
    try self.rope.insert(offset, text);
    if (self.lsp.uri != null) self.lsp.changes.appendAssumeCapacity(.{ .start = position, .end = position, .text = owned });
    self.shiftTokensForInsert(position.line, position.byte, text);
    self.shiftDiagnosticsForInsert(position.line, position.byte, text);
    self.version += 1;
    self.invalidateHighlight(row);
}

fn replayRemove(self: *Editor, start: usize, end: usize) Allocator.Error!void {
    const row = self.rope.lineOf(start);
    const from = try self.lspPosition(start);
    const to = try self.lspPosition(end);
    if (self.lsp.uri != null) try self.lsp.changes.ensureUnusedCapacity(self.allocator, 1);
    try self.rope.delete(start, end);
    if (self.lsp.uri != null) self.lsp.changes.appendAssumeCapacity(.{ .start = from, .end = to, .text = &.{} });
    self.shiftTokensForDelete(from.line, from.byte, to.line, to.byte);
    self.shiftDiagnosticsForDelete(from.line, to.line);
    self.version += 1;
    self.invalidateHighlight(row);
}

/// The text was replaced as a whole (a file was loaded into the editor).
fn textReplaced(self: *Editor) void {
    self.version += 1;
    self.semantic_tokens.clearRetainingCapacity();
    self.clearDiagnostics();
    self.lsp.clearChanges(self.allocator);
    self.lsp.resync = true;
}

fn lspPosition(self: *Editor, offset: usize) Allocator.Error!LspPosition {
    const row = self.rope.lineOf(offset);
    const byte = offset - self.rope.lineStart(row);
    var utf16: usize = byte;
    if (self.lsp.uri != null) {
        self.change_line.clearRetainingCapacity();
        try self.rope.appendRange(self.allocator, self.rope.lineStart(row), offset, &self.change_line);
        utf16 = utf16Length(self.change_line.items);
    }
    return .{ .line = row, .byte = byte, .utf16 = utf16 };
}

/// The length of UTF-8 text in UTF-16 units; an invalid byte counts as one
/// unit.
pub fn utf16Length(text: []const u8) usize {
    var units: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + len <= text.len) {
            if (std.unicode.utf8Decode(text[i .. i + len])) |cp| {
                units += if (cp >= 0x10000) 2 else 1;
                i += len;
                continue;
            } else |_| {}
        }
        units += 1;
        i += 1;
    }
    return units;
}

/// The byte column of UTF-16 column `units` in `line`.
pub fn byteOfUtf16(line: []const u8, units: usize) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < line.len and count < units) {
        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        if (i + len <= line.len) {
            if (std.unicode.utf8Decode(line[i .. i + len])) |cp| {
                count += if (cp >= 0x10000) 2 else 1;
                i += len;
                continue;
            } else |_| {}
        }
        count += 1;
        i += 1;
    }
    return i;
}

pub fn clearDiagnostics(self: *Editor) void {
    for (self.diagnostics.items) |diagnostic| self.allocator.free(diagnostic.message);
    self.diagnostics.clearRetainingCapacity();
}

/// Takes the diagnostics, whose messages become the editor's; rows past
/// the end go on the last line.
pub fn setDiagnostics(self: *Editor, diagnostics: []Diagnostic) Allocator.Error!void {
    self.clearDiagnostics();
    try self.diagnostics.appendSlice(self.allocator, diagnostics);
    const last = self.rope.lineCount() - 1;
    for (self.diagnostics.items) |*diagnostic| diagnostic.row = @min(diagnostic.row, last);
    std.mem.sort(Diagnostic, self.diagnostics.items, {}, struct {
        fn lessThan(_: void, a: Diagnostic, b: Diagnostic) bool {
            return a.row < b.row;
        }
    }.lessThan);
}

/// The mark of `row`: its first error, else its first warning.
pub fn diagnosticAt(self: Editor, row: usize) ?Diagnostic {
    var found: ?Diagnostic = null;
    for (self.diagnostics.items) |diagnostic| {
        if (diagnostic.row != row) continue;
        if (diagnostic.is_error) return diagnostic;
        if (found == null) found = diagnostic;
    }
    return found;
}

/// Lines inserted below a mark's line, or a line break typed at its
/// start, move it down.
fn shiftDiagnosticsForInsert(self: *Editor, row: usize, col: usize, text: []const u8) void {
    const new_lines = std.mem.count(u8, text, "\n");
    if (new_lines == 0) return;
    for (self.diagnostics.items) |*diagnostic| {
        if (diagnostic.row > row or (diagnostic.row == row and col == 0)) diagnostic.row += new_lines;
    }
}

/// The marks of deleted lines go; the line joined to `start_row` keeps
/// its marks there.
fn shiftDiagnosticsForDelete(self: *Editor, start_row: usize, end_row: usize) void {
    if (start_row == end_row) return;
    var kept: usize = 0;
    for (self.diagnostics.items) |diagnostic| {
        var d = diagnostic;
        if (d.row > start_row and d.row < end_row) {
            self.allocator.free(d.message);
            continue;
        }
        if (d.row >= end_row) d.row -= end_row - start_row;
        self.diagnostics.items[kept] = d;
        kept += 1;
    }
    self.diagnostics.shrinkRetainingCapacity(kept);
}

fn shiftTokensForInsert(self: *Editor, row: usize, col: usize, text: []const u8) void {
    if (self.semantic_tokens.items.len == 0) return;
    const new_lines = std.mem.count(u8, text, "\n");
    const last_length = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| text.len - i - 1 else text.len;
    var kept: usize = 0;
    for (self.semantic_tokens.items) |token| {
        var t = token;
        if (t.row == row and t.end > col) {
            if (t.start >= col) {
                t.row += new_lines;
                if (new_lines == 0) {
                    t.start += text.len;
                    t.end += text.len;
                } else {
                    t.start = t.start - col + last_length;
                    t.end = t.end - col + last_length;
                }
            } else if (new_lines == 0) {
                // Typed inside the token: it grows.
                t.end += text.len;
            } else continue;
        } else if (t.row > row) {
            t.row += new_lines;
        }
        self.semantic_tokens.items[kept] = t;
        kept += 1;
    }
    self.semantic_tokens.shrinkRetainingCapacity(kept);
}

fn shiftTokensForDelete(self: *Editor, start_row: usize, start_col: usize, end_row: usize, end_col: usize) void {
    if (self.semantic_tokens.items.len == 0) return;
    var kept: usize = 0;
    for (self.semantic_tokens.items) |token| {
        var t = token;
        if (t.row < start_row or (t.row == start_row and t.end <= start_col)) {
            // Before the deleted range.
        } else if (t.row > end_row) {
            t.row -= end_row - start_row;
        } else if (t.row == end_row and t.start >= end_col) {
            t.row = start_row;
            t.start = start_col + (t.start - end_col);
            t.end = start_col + (t.end - end_col);
        } else if (start_row == end_row and t.start <= start_col and t.end >= end_col) {
            // Deleted inside the token: it shrinks.
            t.end -= end_col - start_col;
            if (t.end == t.start) continue;
        } else continue;
        self.semantic_tokens.items[kept] = t;
        kept += 1;
    }
    self.semantic_tokens.shrinkRetainingCapacity(kept);
}

/// Replaces the highlighting with the server's tokens (LSP's relative
/// encoding: line delta, start delta, length, type, modifiers), given the
/// server's position encoding and a way to tell token categories.
pub fn setSemanticTokens(
    self: *Editor,
    data: []const u32,
    utf16: bool,
    context: anytype,
    comptime categoryOf: fn (@TypeOf(context), u32, u32) ?syntax.Category,
) !void {
    self.semantic_tokens.clearRetainingCapacity();
    const line_count = self.rope.lineCount();
    var row: usize = 0;
    var start: usize = 0;
    var line_row: ?usize = null;
    var i: usize = 0;
    while (i + 5 <= data.len) : (i += 5) {
        if (data[i] != 0) start = 0;
        row += data[i];
        start += data[i + 1];
        if (row >= line_count) break;
        const category = categoryOf(context, data[i + 3], data[i + 4]) orelse continue;
        const line_length = self.contentLength(row);
        var from = start;
        var to = start + data[i + 2];
        if (utf16) {
            if (line_row != row) {
                self.change_line.clearRetainingCapacity();
                try self.rope.appendRange(self.allocator, self.rope.lineStart(row), self.contentEnd(row), &self.change_line);
                line_row = row;
            }
            from = byteOfUtf16(self.change_line.items, from);
            to = byteOfUtf16(self.change_line.items, to);
        }
        from = @min(from, line_length);
        to = @min(to, line_length);
        if (from >= to) continue;
        try self.semantic_tokens.append(self.allocator, .{ .row = row, .start = from, .end = to, .category = category });
    }
}

// ---------------------------------------------------------------------------
// Code completion support
// ---------------------------------------------------------------------------

/// LiteEditorWidget::textUnderCursor: the text before the cursor matched by
/// `[a-zA-Z0-9_.]+[a-zA-Z0-9_.:]*$`, as its start column and its text
/// (valid until the next call).
pub fn completionPrefix(self: *Editor) !struct { start: usize, text: []const u8 } {
    const line = (try self.loadLine(self.row))[0..self.col];
    var start = line.len;
    while (start > 0 and isPrefixChar(line[start - 1])) start -= 1;
    while (start < line.len and line[start] == ':') start += 1;
    return .{ .start = start, .text = line[start..] };
}

fn isPrefixChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == ':';
}

pub fn cursorInStringOrComment(self: *Editor) !bool {
    const line = try self.copyLine(self.row);
    defer self.allocator.free(line);
    return self.isInStringOrComment(line, self.col);
}

/// The screen cell of byte column `col` in line `row`, if it was on screen
/// in the last drawing.
pub fn screenCell(self: *Editor, row: usize, col: usize) !?struct { x: i17, y: i17 } {
    const area = self.text_area orelse return null;
    if (row < self.scroll_row or row >= self.scroll_row + area.height) return null;
    const line = try self.loadLine(row);
    const column = text_layout.columnOf(line, @min(col, line.len), self.width_method);
    if (column < self.scroll_column or column >= self.scroll_column + area.width) return null;
    return .{ .x = area.x + @as(i17, @intCast(column - self.scroll_column)), .y = area.y + @as(i17, @intCast(row - self.scroll_row)) };
}

/// The offset of a language server position, clamped to the text.
pub fn offsetOfPosition(self: *Editor, line: usize, character: usize, utf16: bool) !usize {
    if (line >= self.rope.lineCount()) return self.rope.len();
    const start = self.rope.lineStart(line);
    const length = self.contentLength(line);
    if (!utf16) return start + @min(character, length);
    self.change_line.clearRetainingCapacity();
    try self.rope.appendRange(self.allocator, start, start + length, &self.change_line);
    return start + byteOfUtf16(self.change_line.items, character);
}

/// The byte at `offset`, or null at the end of a line or the text.
pub fn byteAt(self: *Editor, offset: usize) !?u8 {
    if (offset >= self.rope.len()) return null;
    var byte: std.ArrayList(u8) = .empty;
    defer byte.deinit(self.allocator);
    try self.rope.appendRange(self.allocator, offset, offset + 1, &byte);
    return if (byte.items[0] == '\n' or byte.items[0] == '\r') null else byte.items[0];
}

/// The line up to the cursor; valid until the next call.
pub fn textBeforeCursor(self: *Editor) ![]const u8 {
    return (try self.loadLine(self.row))[0..self.col];
}

/// The offset `units` (in the server's units) after the cursor, within
/// the line.
pub fn offsetAfterCursor(self: *Editor, units: usize, utf16: bool) !usize {
    const line = try self.loadLine(self.row);
    const after = line[self.col..];
    const bytes = if (utf16) byteOfUtf16(after, units) else @min(units, after.len);
    return self.cursorOffset() + bytes;
}

pub fn cursorOffsetPublic(self: Editor) usize {
    return self.cursorOffset();
}

pub const Replacement = struct { start: usize, end: usize, text: []const u8 };

/// Inserts a completion as one undo step (LiteCompleter::insertCompletion):
/// `main` replaces the typed word, `additional` (such as an include the
/// server adds) are applied with it, and `select_start` to `select_end` of
/// the inserted text are selected (the cursor goes there when empty).
pub fn applyCompletion(self: *Editor, main: Replacement, select_start: usize, select_end: usize, additional: []const Replacement) !void {
    self.beginAction();
    errdefer self.endAction() catch {};
    var edits: std.ArrayList(Replacement) = .empty;
    defer edits.deinit(self.allocator);
    try edits.append(self.allocator, main);
    var shift: isize = 0;
    for (additional) |edit| {
        // Edits that overlap the main one are left out.
        if (edit.end > main.start and edit.start < main.end) continue;
        if (edit.end <= main.start) shift += @as(isize, @intCast(edit.text.len)) - @as(isize, @intCast(edit.end - edit.start));
        try edits.append(self.allocator, edit);
    }
    std.sort.insertion(Replacement, edits.items, {}, struct {
        fn later(_: void, a: Replacement, b: Replacement) bool {
            return a.start > b.start;
        }
    }.later);
    for (edits.items) |edit| {
        try self.deleteRange(edit.start, edit.end);
        try self.insertAt(edit.start, edit.text);
    }
    const base: usize = @intCast(@as(isize, @intCast(main.start)) + shift);
    self.anchor = if (select_start != select_end) self.posOf(base + select_start) else null;
    self.setCursor(base + select_end);
    self.follow_cursor = true;
    self.markModified();
    try self.endAction();
}

/// The whole text, for the language server.
pub fn appendText(self: *Editor, out: *std.ArrayList(u8)) !void {
    try self.rope.appendRange(self.allocator, 0, self.rope.len(), out);
}

/// The semantic tokens of `row` as highlighting spans.
fn tokenSpans(self: *Editor, row: usize, out: *std.ArrayList(syntax.Span), allocator: Allocator) !void {
    const tokens = self.semantic_tokens.items;
    var low: usize = 0;
    var high: usize = tokens.len;
    while (low < high) {
        const mid = (low + high) / 2;
        if (tokens[mid].row < row) low = mid + 1 else high = mid;
    }
    var end: usize = 0;
    for (tokens[low..]) |token| {
        if (token.row != row) break;
        // Spans must not overlap.
        if (token.start < end) continue;
        try out.append(allocator, .{ .start = token.start, .end = token.end, .category = token.category });
        end = token.end;
    }
}

fn dispatchKey(self: *Editor, key: Key) !void {
    const left_keys = [_]u21{ Key.left, Key.kp_left };
    const right_keys = [_]u21{ Key.right, Key.kp_right };
    const up_keys = [_]u21{ Key.up, Key.kp_up };
    const down_keys = [_]u21{ Key.down, Key.kp_down };
    const page_up_keys = [_]u21{ Key.page_up, Key.kp_page_up };
    const page_down_keys = [_]u21{ Key.page_down, Key.kp_page_down };
    const home_keys = [_]u21{ Key.home, Key.kp_home };
    const end_keys = [_]u21{ Key.end, Key.kp_end };
    const enter_keys = [_]u21{ Key.enter, Key.kp_enter };
    const insert_keys = [_]u21{ Key.insert, Key.kp_insert };
    const delete_keys = [_]u21{ Key.delete, Key.kp_delete };
    const none: Key.Modifiers = .{};
    const shift: Key.Modifiers = .{ .shift = true };
    const ctrl: Key.Modifiers = .{ .ctrl = true };

    if (key.matchesAny(&up_keys, ctrl)) return self.scrollBy(-1);
    if (key.matchesAny(&down_keys, ctrl)) return self.scrollBy(1);
    if (key.matchesAny(&page_up_keys, ctrl)) return self.scrollBy(-@as(isize, @intCast(self.view_height)));
    if (key.matchesAny(&page_down_keys, ctrl)) return self.scrollBy(@intCast(self.view_height));
    self.follow_cursor = true;

    if (key.matches(Key.backspace, ctrl)) {
        self.undo.setMode(.plain);
        return self.deleteWordBackward();
    }
    if (key.matchesAny(&delete_keys, ctrl)) {
        self.undo.setMode(.plain);
        return self.deleteWordForward();
    }

    // Movement; with Shift it extends the selection.
    if (moveModifier(key, &left_keys, none)) |extend| {
        if (!extend and self.collapseSelection(.start)) return;
        self.beginMove(extend);
        return self.moveLeft();
    }
    if (moveModifier(key, &right_keys, none)) |extend| {
        if (!extend and self.collapseSelection(.end)) return;
        self.beginMove(extend);
        return self.moveRight();
    }
    if (moveModifier(key, &left_keys, ctrl)) |extend| {
        self.beginMove(extend);
        return self.moveWordLeft();
    }
    if (moveModifier(key, &right_keys, ctrl)) |extend| {
        self.beginMove(extend);
        return self.moveWordRight();
    }
    if (moveModifier(key, &up_keys, none)) |extend| {
        self.beginMove(extend);
        return self.moveUp(1);
    }
    if (moveModifier(key, &down_keys, none)) |extend| {
        self.beginMove(extend);
        return self.moveDown(1);
    }
    if (moveModifier(key, &page_up_keys, none)) |extend| {
        self.beginMove(extend);
        return self.moveUp(self.view_height);
    }
    if (moveModifier(key, &page_down_keys, none)) |extend| {
        self.beginMove(extend);
        return self.moveDown(self.view_height);
    }
    if (moveModifier(key, &home_keys, none)) |extend| {
        self.beginMove(extend);
        return self.moveHome();
    }
    if (moveModifier(key, &end_keys, none)) |extend| {
        self.beginMove(extend);
        return self.moveToLineEnd();
    }
    if (moveModifier(key, &home_keys, ctrl)) |extend| {
        self.beginMove(extend);
        return self.setCursor(0);
    }
    if (moveModifier(key, &end_keys, ctrl)) |extend| {
        self.beginMove(extend);
        return self.setCursor(self.rope.len());
    }

    if (key.matchesAny(&enter_keys, none) or key.matchesAny(&enter_keys, shift)) {
        _ = try self.deleteSelection();
        return self.insertNewline();
    }
    if (key.matchesAny(&insert_keys, none)) {
        self.overwrite = !self.overwrite;
        return;
    }
    if (key.matches(Key.backspace, none)) {
        // LiteIDE unindents (an edit block) when the character before the
        // cursor is a space; otherwise this is a plain deletion.
        if (self.selection() == null and self.col > 0 and (try self.loadLine(self.row))[self.col - 1] == ' ') {
            return self.unindent();
        }
        if (self.selection() == null and try self.autoBackspace()) return;
        self.undo.setMode(.plain);
        if (try self.deleteSelection()) return;
        return self.deleteBackward();
    }
    if (key.matches(Key.backspace, shift)) {
        self.undo.setMode(.plain);
        if (try self.deleteSelection()) return;
        return self.deleteBackward();
    }
    if (key.matchesAny(&delete_keys, none)) {
        self.undo.setMode(.plain);
        if (try self.deleteSelection()) return;
        return self.deleteForward();
    }
    if (key.matches(Key.tab, none)) {
        if (self.selection() != null) return self.indentSelection(true);
        return self.insertIndent();
    }
    if (key.matches(Key.tab, shift)) {
        if (self.selection() != null) return self.indentSelection(false);
        return self.unindent();
    }

    if (key.text) |text| {
        // Ctrl+Alt with text is AltGr on some systems, so it types.
        const shortcut = key.mods.ctrl != key.mods.alt;
        if (!shortcut and isPrintable(text)) return self.typeKeyText(text);
    }
}

// ---------------------------------------------------------------------------
// Typing, overwrite mode and automatic brackets and quotes
// (LiteEditorWidgetBase::keyPressEvent and autoBackspace)
// ---------------------------------------------------------------------------

pub const LastBrace = struct {
    /// Offset of the closing character.
    offset: usize,
    char: u8,
};

/// QPlainTextEdit's own typing: the selection is replaced; in overwrite
/// mode the character under the cursor is, unless the cursor is at the end
/// of the line.
fn insertTyped(self: *Editor, text: []const u8) !void {
    self.undo.setMode(.plain);
    if (try self.deleteSelection()) return self.insertText(text);
    if (self.overwrite and self.col < self.contentLength(self.row)) {
        const line = try self.loadLine(self.row);
        const start = self.cursorOffset();
        try self.deleteRange(start, start + text_layout.nextBoundary(line, self.col) - self.col);
    }
    return self.insertText(text);
}

/// Moves over the character after the cursor (QTextCursor::Right).
fn stepRight(self: *Editor) void {
    self.anchor = null;
    self.col += 1;
    self.goal_column = null;
}

fn closingFor(self: *Editor, char: u8) ?u8 {
    if (!self.options.auto_braces.allows(char)) return null;
    return switch (char) {
        '{' => '}',
        '(' => ')',
        '[' => ']',
        '\'' => '\'',
        '"' => '"',
        // '`' is paired only in Go.
        else => null,
    };
}

fn typeKeyText(self: *Editor, text: []const u8) !void {
    if (text.len != 1) return self.insertTyped(text);
    const char = text[0];
    const line = try self.copyLine(self.row);
    defer self.allocator.free(line);
    const col = self.col;
    const at_end = col >= line.len;
    const next: ?u8 = if (at_end) null else line[col];
    const before: ?u8 = if (col == 0) null else line[col - 1];
    const lexer = self.textLexer();

    // A quote typed at the end of a string steps over the closing quote.
    if (lexer.lang_support and try self.isEndOfString(line, col) and contains(lexer.quotes, char)) {
        if (lexer.backslash and before == '\\') return self.insertTyped(text);
        if (next == char and try self.checkIsMatchBraces(char)) return self.stepRight();
    }

    if (self.brace_before_key == null and !try self.canAutoComplete(line, col)) return self.insertTyped(text);
    if (self.brace_before_key) |brace| {
        if (brace.char == char) return self.stepRight();
    }
    if (self.selection() != null) return self.insertTyped(text);
    const closing = self.closingFor(char);
    if (try self.isInStringOrComment(line, col)) return self.insertTyped(text);
    if (closing) |c| {
        if (contains(lexer.quotes, c) and lexer.backslash and before == '\\') return self.insertTyped(text);
    }
    switch (char) {
        ')', ']', '}' => if (next == char and try self.checkIsMatchBraces(char)) return self.stepRight(),
        '(', '[', '{' => if (!at_end) {
            if (next == char) {
                if (try self.checkIsMatchBraces(char)) return self.stepRight();
            } else if (search.isLetterOrNumber(codepointAt(line, col))) {
                return self.insertTyped(text);
            }
        },
        '"', '\'', '`' => if (!at_end) {
            if (next == char) {
                if (try self.checkIsMatchBraces(char)) return self.stepRight();
            } else {
                if (search.isLetterOrNumber(codepointAt(line, col))) return self.insertTyped(text);
                if (col > 0 and search.isLetterOrNumber(codepointBefore(line, col))) return self.insertTyped(text);
            }
        },
        else => {},
    }
    if (closing) |c| {
        if (try self.checkIsMatchBraces(char)) {
            const offset = self.cursorOffset();
            try self.insertAt(offset, &.{ char, c });
            self.col += 1;
            self.markModified();
            self.last_brace = .{ .offset = offset + 1, .char = c };
            return;
        }
    }
    return self.insertTyped(text);
}

/// LiteEditorWidgetBase::autoBackspace: Backspace between an empty pair
/// deletes both characters, in one undo step.
fn autoBackspace(self: *Editor) !bool {
    if (self.col == 0) return false;
    const line = try self.copyLine(self.row);
    defer self.allocator.free(line);
    const col = self.col;
    if (try self.isInComment(line, col)) return false;
    // At the end of the line the character ahead is the line break.
    const ahead: u8 = if (col < line.len) line[col] else '\n';
    const behind = line[col - 1];
    const lexer = self.textLexer();
    const brackets = (behind == '(' and ahead == ')') or (behind == '[' and ahead == ']') or (behind == '{' and ahead == '}');
    const quotes = (behind == '"' and ahead == '"') or (behind == '\'' and ahead == '\'') or (behind == '`' and ahead == '`');
    if (brackets) {
        if (try self.isInString(line, col)) return false;
    } else if (quotes) {
        if (self.brace_before_key == null and col >= 2 and search.isLetterOrNumber(codepointBefore(line, col - 1))) return false;
        if (!lexer.lang_support) return false;
        if (!contains(lexer.quotes, ahead)) return false;
        if (!try self.isInEmptyString(line, col)) return false;
    } else return false;

    const pos = self.cursorOffset();
    if (brackets) {
        const close: u8 = switch (behind) {
            '(' => ')',
            '[' => ']',
            else => '}',
        };
        const range = try self.bracketRange(behind, pos);
        var before: BracketCount = .{};
        try self.countBrackets(range.start, range.end, behind, close, &before);
        var after: BracketCount = .{};
        try self.countBrackets(range.start, pos - 1, behind, close, &after);
        try self.countBrackets(pos, range.end, behind, close, &after);
        if (after.total() < before.total()) return false;
    }
    try self.deleteRange(pos - 1, pos + 1);
    self.col -= 1;
    self.markModified();
    return true;
}

fn copyLine(self: *Editor, row: usize) ![]u8 {
    return self.allocator.dupe(u8, try self.loadLine(row));
}

fn contains(list: []const u8, char: u8) bool {
    return std.mem.indexOfScalar(u8, list, char) != null;
}

fn codepointAt(line: []const u8, index: usize) u21 {
    const len = std.unicode.utf8ByteSequenceLength(line[index]) catch return line[index];
    if (index + len > line.len) return line[index];
    return std.unicode.utf8Decode(line[index .. index + len]) catch line[index];
}

fn codepointBefore(line: []const u8, index: usize) u21 {
    var start = index - 1;
    while (start > 0 and index - start < 4 and line[start] & 0xc0 == 0x80) start -= 1;
    const cp = codepointAt(line, start);
    return if (start + (std.unicode.utf8CodepointSequenceLength(cp) catch 1) == index) cp else line[index - 1];
}

/// What the language's ITextLexer says: KateTextLexer for highlighted
/// languages, BaseTextLexer for plain text.
const TextLexer = struct {
    lang_support: bool,
    quotes: []const u8,
    backslash: bool,
};

fn textLexer(self: *Editor) TextLexer {
    return if (self.language == .plain)
        .{ .lang_support = false, .quotes = "\"", .backslash = false }
    else
        .{ .lang_support = true, .quotes = "\"'", .backslash = true };
}

/// A run of one highlighting category (SyntaxHighlighter's tokens: adjacent
/// spans of the same category are one token).
const Token = struct {
    start: usize,
    end: usize,
    category: syntax.Category,
};

/// The tokens of line `row` and the highlighter state at its end.
fn lineTokens(self: *Editor, row: usize, out: *std.ArrayList(Token)) !syntax.State {
    var brackets: std.ArrayList(syntax.Bracket) = .empty;
    defer brackets.deinit(self.allocator);
    const state = try self.lexBrackets(row, try self.lineStartState(row), &brackets);
    for (self.spans.items) |span| {
        if (span.start == span.end) continue;
        if (out.items.len > 0) {
            const last = &out.items[out.items.len - 1];
            if (last.category == span.category and last.end == span.start) {
                last.end = span.end;
                continue;
            }
        }
        try out.append(self.allocator, .{ .start = span.start, .end = span.end, .category = span.category });
    }
    return state;
}

fn isInComment(self: *Editor, line: []const u8, col: usize) !bool {
    if (!self.textLexer().lang_support) return false;
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(self.allocator);
    const state = try self.lineTokens(self.row, &tokens);
    if (state != .normal and tokens.items.len == 0) {
        // An empty line inside a construct: the last token before it decides.
        var row = self.row;
        while (row > 0) {
            row -= 1;
            tokens.clearRetainingCapacity();
            _ = try self.lineTokens(row, &tokens);
            if (tokens.items.len > 0) return tokens.items[tokens.items.len - 1].category == .comment;
        }
        return false;
    }
    const extra: usize = if (col == line.len) 1 else 0;
    for (tokens.items) |token| {
        if (token.category == .comment and col >= token.start and col < token.end + extra) return true;
    }
    return false;
}

fn stringToken(self: *Editor, col: usize, comptime test_fn: fn (Token, usize) bool) !bool {
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(self.allocator);
    _ = try self.lineTokens(self.row, &tokens);
    for (tokens.items) |token| {
        if (token.category == .string and test_fn(token, col)) return true;
    }
    return false;
}

fn coversColumn(token: Token, col: usize) bool {
    return col >= token.start and col < token.end;
}

fn coversColumnOfEmpty(token: Token, col: usize) bool {
    return coversColumn(token, col) and token.end - token.start == 2;
}

fn endsBeforeColumn(token: Token, col: usize) bool {
    return col + 1 == token.end;
}

fn isInString(self: *Editor, line: []const u8, col: usize) !bool {
    if (self.textLexer().lang_support) return self.stringToken(col, coversColumn);
    // BaseTextLexer: a quote before and after the cursor on the line.
    if (col == 0) return false;
    return std.mem.indexOfScalar(u8, line[col..], '"') != null and std.mem.indexOfScalar(u8, line[0..col], '"') != null;
}

fn isInEmptyString(self: *Editor, line: []const u8, col: usize) !bool {
    if (self.textLexer().lang_support) return self.stringToken(col, coversColumnOfEmpty);
    return col > 0 and col < line.len and line[col - 1] == '"' and line[col] == '"';
}

fn isEndOfString(self: *Editor, line: []const u8, col: usize) !bool {
    if (self.textLexer().lang_support) return self.stringToken(col, endsBeforeColumn);
    return col < line.len and line[col] == '"';
}

fn isInStringOrComment(self: *Editor, line: []const u8, col: usize) !bool {
    return try self.isInString(line, col) or try self.isInComment(line, col);
}

fn canAutoComplete(self: *Editor, line: []const u8, col: usize) !bool {
    if (!self.textLexer().lang_support) return true;
    return !try self.isInStringOrComment(line, col);
}

const BracketCount = struct {
    errors: usize = 0,
    still_open: isize = 0,

    /// AutoCompleter::countBracket.
    fn add(count: *BracketCount, opening: u8, closing: u8, char: u8) void {
        if (char == opening) count.still_open += 1 else if (char == closing) count.still_open -= 1;
        if (count.still_open < 0) {
            count.errors += @intCast(-count.still_open);
            count.still_open = 0;
        }
    }

    fn total(count: BracketCount) usize {
        return count.errors + @as(usize, @intCast(count.still_open));
    }
};

/// AutoCompleter::countBrackets over the code brackets in [from, end).
fn countBrackets(self: *Editor, from: usize, end: usize, opening: u8, closing: u8, count: *BracketCount) !void {
    if (from >= end) return;
    var brackets: std.ArrayList(syntax.Bracket) = .empty;
    defer brackets.deinit(self.allocator);
    var row = self.rope.lineOf(from);
    var state = try self.lineStartState(row);
    while (row < self.rope.lineCount() and self.rope.lineStart(row) < end) : (row += 1) {
        brackets.clearRetainingCapacity();
        state = try self.lexBrackets(row, state, &brackets);
        const line_start = self.rope.lineStart(row);
        for (brackets.items) |bracket| {
            const position = line_start + bracket.index;
            if (position < from or position >= end) continue;
            count.add(opening, closing, bracket.char);
        }
    }
}

fn isBlockBracket(char: u8) bool {
    return char == '{' or char == '}' or char == '[' or char == ']';
}

/// TextBlockUserData::findPreviousBlockOpenParenthesis: the unmatched '{'
/// or '[' before the cursor.
fn findPreviousBlockOpen(self: *Editor, cursor: usize) !?usize {
    var brackets: std.ArrayList(syntax.Bracket) = .empty;
    defer brackets.deinit(self.allocator);
    const cursor_row = self.rope.lineOf(cursor);
    var ignore: usize = 0;
    var row = cursor_row + 1;
    while (row > 0) {
        row -= 1;
        brackets.clearRetainingCapacity();
        _ = try self.lineBrackets(row, &brackets);
        const line_start = self.rope.lineStart(row);
        var i = brackets.items.len;
        while (i > 0) {
            i -= 1;
            const bracket = brackets.items[i];
            if (!isBlockBracket(bracket.char)) continue;
            if (row == cursor_row and cursor - line_start <= bracket.index + @intFromBool(!bracket.isOpen())) continue;
            if (!bracket.isOpen()) {
                ignore += 1;
            } else if (ignore > 0) {
                ignore -= 1;
            } else {
                return line_start + bracket.index;
            }
        }
    }
    return null;
}

/// TextBlockUserData::findNextBlockClosingParenthesis: just past the
/// unmatched '}' or ']' after the cursor.
fn findNextBlockClose(self: *Editor, cursor: usize) !?usize {
    var brackets: std.ArrayList(syntax.Bracket) = .empty;
    defer brackets.deinit(self.allocator);
    const cursor_row = self.rope.lineOf(cursor);
    var ignore: usize = 0;
    var row = cursor_row;
    var state = try self.lineStartState(row);
    while (row < self.rope.lineCount()) : (row += 1) {
        brackets.clearRetainingCapacity();
        state = try self.lexBrackets(row, state, &brackets);
        const line_start = self.rope.lineStart(row);
        for (brackets.items) |bracket| {
            if (!isBlockBracket(bracket.char)) continue;
            if (row == cursor_row and cursor - line_start + @intFromBool(bracket.isOpen()) > bracket.index) continue;
            if (bracket.isOpen()) {
                ignore += 1;
            } else if (ignore > 0) {
                ignore -= 1;
            } else {
                return line_start + bracket.index + 1;
            }
        }
    }
    return null;
}

/// Where brackets are counted: parentheses within the enclosing block,
/// other brackets in the whole file (in the line, from 5000 lines on).
fn bracketRange(self: *Editor, char: u8, cursor: usize) !struct { start: usize, end: usize } {
    if (char == '(' or char == ')') {
        const start = try self.findPreviousBlockOpen(cursor) orelse 0;
        const end = try self.findNextBlockClose(cursor) orelse self.rope.len();
        return .{ .start = start, .end = end };
    }
    if (self.rope.lineCount() < 5000) return .{ .start = 0, .end = self.rope.len() };
    const row = self.rope.lineOf(cursor);
    const next = if (row + 1 < self.rope.lineCount()) self.rope.lineStart(row + 1) else self.rope.len() + 1;
    return .{ .start = self.rope.lineStart(row), .end = next };
}

/// LiteEditorWidgetBase::checkIsMatchBraces: false when typing `char` at
/// the cursor would fix unbalanced brackets, so no partner is added (and a
/// closing bracket is typed rather than stepped over).
fn checkIsMatchBraces(self: *Editor, char: u8) !bool {
    const opening: u8, const closing: u8 = switch (char) {
        '(', ')' => .{ '(', ')' },
        '[', ']' => .{ '[', ']' },
        '{', '}' => .{ '{', '}' },
        else => return true,
    };
    const cursor = self.cursorOffset();
    const range = try self.bracketRange(char, cursor);
    var before: BracketCount = .{};
    try self.countBrackets(range.start, range.end, opening, closing, &before);
    var after: BracketCount = .{};
    try self.countBrackets(range.start, cursor, opening, closing, &after);
    after.add(opening, closing, char);
    try self.countBrackets(cursor, range.end, opening, closing, &after);
    return after.total() >= before.total();
}

/// For a movement key: false if pressed with `base` modifiers, true if with
/// `base` plus Shift (extend the selection), null otherwise.
fn moveModifier(key: Key, codepoints: []const u21, base: Key.Modifiers) ?bool {
    if (key.matchesAny(codepoints, base)) return false;
    var extended = base;
    extended.shift = true;
    if (key.matchesAny(codepoints, extended)) return true;
    return null;
}

fn isPrintable(text: []const u8) bool {
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return text.len > 0;
}

/// Replaces the selection, if any, with pasted text, exactly as given apart
/// from converting its line endings to the buffer's.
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

    const own_action = self.undo.open == null;
    if (own_action) self.beginAction();
    errdefer if (own_action) self.endAction() catch {};
    _ = try self.deleteSelection();

    const offset = self.cursorOffset();
    try self.insertAt(offset, normalized.items);
    self.setCursor(offset + normalized.items.len);
    self.markModified();
    if (own_action) try self.endAction();
}

/// Moves the cursor to a 0-based line and byte column, clamped to the text
/// and snapped to the start of the unit containing the column, and scrolls so
/// the line is in the middle of the view.
pub fn goTo(self: *Editor, row: usize, byte_column: usize) !void {
    self.anchor = null;
    self.row = @min(row, self.rope.lineCount() - 1);
    const line = try self.loadLine(self.row);
    self.col = if (byte_column >= line.len) line.len else text_layout.prevBoundary(line, byte_column + 1);
    self.goal_column = null;
    // QPlainTextEdit::centerCursor: the last line goes no higher than the
    // bottom of the view.
    self.scroll_row = @min(self.row -| self.view_height / 2, self.rope.lineCount() -| self.view_height);
    self.follow_cursor = true;
}

/// What LiteEditorWidgetBase::saveState keeps for navigation: the scroll
/// position and the cursor (code folding aside, which zedit lacks).
pub const ViewState = struct {
    scroll_row: usize = 0,
    scroll_column: usize = 0,
    row: usize = 0,
    /// Byte offset in the line.
    col: usize = 0,

    pub fn eql(a: ViewState, b: ViewState) bool {
        return std.meta.eql(a, b);
    }
};

pub fn viewState(self: Editor) ViewState {
    return .{ .scroll_row = self.scroll_row, .scroll_column = self.scroll_column, .row = self.row, .col = self.col };
}

/// LiteEditorWidgetBase::restoreState: the cursor and the scroll position
/// come back, clamped to the text as it is now.
pub fn restoreViewState(self: *Editor, state: ViewState) !void {
    self.anchor = null;
    self.goal_column = null;
    self.row = @min(state.row, self.rope.lineCount() - 1);
    const line = try self.loadLine(self.row);
    self.col = if (state.col >= line.len) line.len else text_layout.prevBoundary(line, state.col + 1);
    self.scroll_row = @min(state.scroll_row, self.rope.lineCount() - 1);
    self.scroll_column = state.scroll_column;
    self.follow_cursor = true;
    // The restored position is not added to the history; it is the base for
    // the next change.
    self.nav_seen = .{ .row = self.row, .col = self.col };
    self.nav_state = self.viewState();
    self.nav_interesting = true;
}

/// LiteEditorWidgetBase::slotCursorPositionChanged, run after each event:
/// when the cursor has moved, either the position is remembered, or (the
/// time after, if the line changed) the remembered position is returned
/// for the navigation history.
pub fn takeNavigationState(self: *Editor) ?ViewState {
    const cursor: Pos = .{ .row = self.row, .col = self.col };
    if (self.nav_seen) |seen| if (seen.row == cursor.row and seen.col == cursor.col) return null;
    self.nav_seen = cursor;
    if (!self.nav_interesting) {
        self.nav_state = self.viewState();
        self.nav_interesting = true;
        return null;
    }
    if (self.nav_last_line == self.row) return null;
    self.nav_last_line = self.row;
    self.nav_interesting = false;
    return self.nav_state;
}

// ---------------------------------------------------------------------------
// The mouse (QPlainTextEdit and LiteEditorWidgetBase)
// ---------------------------------------------------------------------------

const MouseMode = enum { none, character, word, line };

pub const MouseAction = enum {
    none,
    /// A right click; the cursor is where the menu is for.
    context_menu,
    /// Ctrl+click (LiteEditorWidgetBase::mouseReleaseEvent's openLink).
    go_to_definition,
};

/// The cursor position under the event. Outside the text area it is
/// clamped, one line or column past the edge so a drag scrolls.
fn positionAt(self: *Editor, e: mouse.Event) !Pos {
    const area = self.text_area orelse return self.cursorPos();
    const y = e.row - area.y;
    const last = self.rope.lineCount() - 1;
    const row = if (y < 0)
        self.scroll_row -| 1
    else if (y >= area.height)
        @min(last, self.scroll_row + area.height)
    else
        @min(last, self.scroll_row + @as(usize, @intCast(y)));
    const x = e.col - area.x;
    const column = if (x < 0)
        self.scroll_column -| 1
    else if (x >= area.width)
        self.scroll_column + area.width
    else
        self.scroll_column + @as(usize, @intCast(x));
    const line = try self.loadLine(row);
    return .{ .row = row, .col = text_layout.cursorAtColumn(line, column, self.width_method) };
}

/// Whether the event is over the text or the line numbers.
pub fn containsMouse(self: Editor, e: mouse.Event) bool {
    const area = self.text_area orelse return false;
    const rect: mouse.Rect = .{ .x = area.x - self.gutter_width, .y = area.y, .width = area.width + self.gutter_width, .height = area.height };
    return e.in(rect);
}

fn inGutter(self: Editor, e: mouse.Event) bool {
    const area = self.text_area orelse return false;
    return e.col < area.x and e.col >= area.x - self.gutter_width;
}

/// The whole line `row` with its line ending, as LiteIDE's line number
/// area and a triple click select it.
fn wholeLine(self: Editor, row: usize) Range {
    const end = if (row + 1 < self.rope.lineCount()) self.rope.lineStart(row + 1) else self.rope.len();
    return .{ .start = self.rope.lineStart(row), .end = end };
}

fn wordRange(self: *Editor, pos: Pos) !Range {
    const line = try self.loadLine(pos.row);
    const word = wordUnderCursor(line, pos.col);
    const start = self.rope.lineStart(pos.row);
    return .{ .start = start + word.start, .end = start + word.end };
}

/// `dragging` is set for the moves and the release that follow a press in
/// the editor, wherever they happen.
pub fn handleMouse(self: *Editor, e: mouse.Event, dragging: bool) !MouseAction {
    if (e.isWheel()) {
        const lines = e.wheelLines();
        // QAbstractScrollArea: Alt turns the wheel horizontal.
        if (e.button == .wheel_left or e.button == .wheel_right or (e.alt and lines != 0)) {
            const left = e.button == .wheel_left or lines < 0;
            self.scroll_column = if (left) self.scroll_column -| mouse.wheel_lines else self.scroll_column + mouse.wheel_lines;
            self.follow_cursor = false;
        } else if (lines != 0) {
            self.scrollBy(lines);
        }
        return .none;
    }
    switch (e.kind) {
        .press => return self.mousePress(e),
        .drag => if (dragging and self.mouse_mode != .none) {
            self.mouse_dragged = true;
            try self.extendSelectionTo(try self.positionAt(e));
        },
        .release => if (dragging) {
            const mode = self.mouse_mode;
            self.mouse_mode = .none;
            if (e.button == .left and e.ctrl and !e.shift and !self.mouse_dragged and mode == .character) return .go_to_definition;
        },
        .motion => {},
    }
    return .none;
}

fn mousePress(self: *Editor, e: mouse.Event) !MouseAction {
    self.startKey();
    self.follow_cursor = true;
    self.goal_column = null;
    self.mouse_dragged = false;
    const pos = try self.positionAt(e);
    const offset = self.offsetOf(pos);
    switch (e.button) {
        .left => {},
        // LiteEditorWidgetBase::mousePressEvent: a right click outside the
        // selection moves the cursor there.
        .right => {
            const range = self.selection();
            if (range == null or offset < range.?.start or offset > range.?.end) {
                self.anchor = null;
                self.setCursor(offset);
            }
            return .context_menu;
        },
        else => return .none,
    }
    if (self.inGutter(e)) {
        // extraAreaMouseEvent: the line, extended by lines while dragging.
        self.mouse_mode = .line;
        self.mouse_anchor = self.wholeLine(pos.row);
        self.select(self.mouse_anchor.start, self.mouse_anchor.end);
        return .none;
    }
    switch (e.clicks) {
        1 => {
            self.mouse_mode = .character;
            if (e.shift) {
                if (self.anchor == null) self.anchor = self.cursorPos();
            } else {
                self.anchor = null;
            }
            self.row = pos.row;
            self.col = pos.col;
            self.mouse_anchor = .{ .start = self.offsetOf(self.anchor orelse pos), .end = offset };
        },
        2 => {
            self.mouse_mode = .word;
            self.mouse_anchor = try self.wordRange(pos);
            self.select(self.mouse_anchor.start, self.mouse_anchor.end);
        },
        else => {
            self.mouse_mode = .line;
            self.mouse_anchor = self.wholeLine(pos.row);
            self.select(self.mouse_anchor.start, self.mouse_anchor.end);
        },
    }
    return .none;
}

/// QWidgetTextControl's drag: by characters, words or lines, from the
/// text the press selected.
fn extendSelectionTo(self: *Editor, pos: Pos) !void {
    self.follow_cursor = true;
    self.goal_column = null;
    const offset = self.offsetOf(pos);
    switch (self.mouse_mode) {
        .none => {},
        .character => self.select(self.mouse_anchor.start, offset),
        .word => {
            const word = try self.wordRange(pos);
            if (offset < self.mouse_anchor.start) {
                self.select(self.mouse_anchor.end, word.start);
            } else {
                self.select(self.mouse_anchor.start, @max(self.mouse_anchor.end, word.end));
            }
        },
        .line => {
            const line = self.wholeLine(pos.row);
            if (line.start < self.mouse_anchor.start) {
                self.select(self.mouse_anchor.end, line.start);
            } else {
                self.select(self.mouse_anchor.start, line.end);
            }
        },
    }
}

pub fn lineCount(self: Editor) usize {
    return self.rope.lineCount();
}

// ---------------------------------------------------------------------------
// Positions and the selection
// ---------------------------------------------------------------------------

pub const Pos = struct { row: usize, col: usize };
pub const Range = struct { start: usize, end: usize };

fn cursorPos(self: Editor) Pos {
    return .{ .row = self.row, .col = self.col };
}

fn offsetOf(self: Editor, pos: Pos) usize {
    return self.rope.lineStart(pos.row) + pos.col;
}

/// The position of byte `offset`; an offset between '\r' and '\n' maps to
/// the end of the line's content.
fn posOf(self: Editor, offset: usize) Pos {
    const row = self.rope.lineOf(offset);
    return .{ .row = row, .col = @min(offset - self.rope.lineStart(row), self.contentLength(row)) };
}

fn setCursor(self: *Editor, offset: usize) void {
    const pos = self.posOf(offset);
    self.row = pos.row;
    self.col = pos.col;
    self.goal_column = null;
}

/// The selected bytes, or null when nothing is selected.
pub fn selection(self: Editor) ?Range {
    const anchor = self.anchor orelse return null;
    const a = self.offsetOf(anchor);
    const c = self.cursorOffset();
    if (a == c) return null;
    return .{ .start = @min(a, c), .end = @max(a, c) };
}

fn beginMove(self: *Editor, extend: bool) void {
    if (extend) {
        if (self.anchor == null) self.anchor = self.cursorPos();
    } else {
        self.anchor = null;
    }
}

/// Left or Right without Shift on a selection only moves the cursor to the
/// selection's start or end, as in QTextCursor.
fn collapseSelection(self: *Editor, side: enum { start, end }) bool {
    const range = self.selection() orelse return false;
    self.anchor = null;
    self.setCursor(if (side == .start) range.start else range.end);
    return true;
}

fn selectAll(self: *Editor) void {
    self.anchor = .{ .row = 0, .col = 0 };
    self.setCursor(self.rope.len());
}

/// Deletes the selection; returns false (and drops the anchor) when there is
/// none.
fn deleteSelection(self: *Editor) !bool {
    const range = self.selection() orelse {
        self.anchor = null;
        return false;
    };
    try self.deleteRange(range.start, range.end);
    self.anchor = null;
    self.setCursor(range.start);
    self.markModified();
    return true;
}

/// Cursor and anchor offsets carried through a sequence of edits, adjusted
/// the way QTextCursor adjusts them.
const Tracked = struct {
    cursor: usize,
    anchor: usize,

    fn inserted(t: *Tracked, at: usize, n: usize) void {
        if (t.cursor > at or (t.cursor == at and t.anchor >= t.cursor)) t.cursor += n;
        if (t.anchor >= at) t.anchor += n;
    }

    fn removed(t: *Tracked, at: usize, n: usize) void {
        inline for (.{ &t.cursor, &t.anchor }) |x| {
            if (x.* > at) x.* = if (x.* < at + n) at else x.* - n;
        }
    }
};

fn track(self: Editor) Tracked {
    const cursor = self.cursorOffset();
    return .{ .cursor = cursor, .anchor = if (self.anchor) |a| self.offsetOf(a) else cursor };
}

fn trackedInsert(self: *Editor, t: *Tracked, at: usize, text: []const u8) !void {
    try self.insertAt(at, text);
    t.inserted(at, text.len);
}

fn trackedDelete(self: *Editor, t: *Tracked, start: usize, end: usize) !void {
    try self.deleteRange(start, end);
    t.removed(start, end - start);
}

/// Places the cursor and the anchor (if `keep_selection`) from `t`.
fn finishTracked(self: *Editor, t: Tracked, keep_selection: bool) void {
    self.setCursor(t.cursor);
    self.anchor = if (keep_selection and t.anchor != t.cursor) self.posOf(t.anchor) else null;
}

/// Selects `start..end` with the cursor at `cursor_at`.
fn select(self: *Editor, anchor_at: usize, cursor_at: usize) void {
    self.setCursor(cursor_at);
    self.anchor = if (anchor_at != cursor_at) self.posOf(anchor_at) else null;
}

/// The whole lines the selection touches (or the cursor line): a selection
/// ending at the start of a line does not include that line.
fn selectedRows(self: Editor) struct { first: usize, last: usize } {
    const range = self.selection() orelse return .{ .first = self.row, .last = self.row };
    const first = self.rope.lineOf(range.start);
    var last = self.rope.lineOf(range.end);
    if (last > first and range.end == self.rope.lineStart(last)) last -= 1;
    return .{ .first = first, .last = last };
}

// ---------------------------------------------------------------------------
// Find and replace (LiteIDE FindEditor)
// ---------------------------------------------------------------------------

/// What LiteIDE puts into the find field: the selection, or else the word
/// under the cursor. Only the selection's first line is used, since the
/// field holds one line.
pub fn findSeed(self: *Editor, out: *std.ArrayList(u8)) !void {
    if (self.selection()) |range| {
        const row = self.rope.lineOf(range.start);
        const end = @min(range.end, self.contentEnd(row));
        if (end > range.start) try self.rope.appendRange(self.allocator, range.start, end, out);
        return;
    }
    const line = try self.loadLine(self.row);
    const word = wordUnderCursor(line, self.col);
    try out.appendSlice(self.allocator, line[word.start..word.end]);
}

/// QTextCursor::select(WordUnderCursor): StartOfWord, then EndOfWord with
/// Qt's word separators.
fn wordUnderCursor(line: []const u8, col: usize) Range {
    const isWordChar = struct {
        fn f(c: u8) bool {
            return !text_layout.isBlank(c) and !text_layout.isWordSeparator(c);
        }
    }.f;
    var start = col;
    // StartOfWord does not move at the end of a line after a blank or a
    // separator.
    const at_end_after_break = col == line.len and col > 0 and !isWordChar(line[col - 1]);
    if (!at_end_after_break) {
        while (start > 0 and isWordChar(line[start - 1])) start -= 1;
    }
    var end = start;
    if (end < line.len) {
        if (text_layout.isWordSeparator(line[end])) {
            while (end < line.len and text_layout.isWordSeparator(line[end])) end += 1;
        } else {
            while (end < line.len and isWordChar(line[end])) end += 1;
        }
    }
    return .{ .start = start, .end = end };
}

/// FindEditor::findHelper: searches from the end of the selection (or the
/// start, backward), wrapping around if asked, and selects the match with
/// the cursor at its end. Returns the new cursor position, or null if
/// nothing was found.
pub fn findNext(self: *Editor, finder: *search.Finder, backward: bool, wrap_around: bool) !?Pos {
    const from = if (self.selection()) |range| (if (backward) range.start else range.end) else self.cursorOffset();
    var found = try self.findFrom(finder, from, backward);
    if (found == null and wrap_around) found = try self.findFrom(finder, if (backward) self.rope.len() + 1 else 0, backward);
    const range = found orelse return null;
    self.select(range.start, range.end);
    self.follow_cursor = true;
    return self.cursorPos();
}

/// QTextDocument::find from offset `from`. Every line counts one more
/// position for its line break, as a QTextBlock does.
fn findFrom(self: *Editor, finder: *search.Finder, from: usize, backward: bool) !?Range {
    var pos = from;
    if (backward) {
        if (pos == 0) return null;
        pos -= 1;
    }
    const line_count = self.rope.lineCount();
    var row = self.rope.lineOf(@min(pos, self.rope.len()));
    var offset: isize = @intCast(@min(pos - self.rope.lineStart(row), self.contentLength(row)));
    if (!backward) {
        while (row < line_count) : (row += 1) {
            const line = try self.loadLine(row);
            if (try finder.findInLine(line, offset, false)) |span| return self.lineRangeOf(row, span);
            offset = 0;
        }
        return null;
    }
    const is_regex = finder.regex != null;
    // A plain-text search starting on a line break starts before it.
    if (!is_regex and offset == self.contentLength(row)) offset -= 1;
    while (true) {
        const line = try self.loadLine(row);
        if (try finder.findInLine(line, offset, true)) |span| return self.lineRangeOf(row, span);
        if (row == 0) return null;
        row -= 1;
        const len: isize = @intCast(self.contentLength(row));
        offset = if (is_regex) len else len - 1;
    }
}

fn lineRangeOf(self: Editor, row: usize, span: search.Span) Range {
    const start = self.rope.lineStart(row);
    return .{ .start = start + span.start, .end = start + span.end };
}

pub const ReplaceResult = struct {
    replaced: usize,
    /// Only for a limited count: whether the next match was selected.
    next: enum { none, found, not_found } = .none,
};

/// FindEditor::replaceHelper: replaces matches from the selection start (or
/// the cursor) onward, wrapping around to stop where it began, as one undo
/// step. With a `limit`, the match after the last replaced one is selected.
pub fn replace(self: *Editor, finder: *search.Finder, replace_text: []const u8, wrap_around: bool, limit: ?usize) !ReplaceResult {
    self.beginAction();
    var t = self.track();
    const result = self.replaceLoop(finder, replace_text, wrap_around, limit, &t) catch |err| {
        self.finishTracked(t, true);
        self.endAction() catch {};
        return err;
    };
    self.finishTracked(t, true);
    self.follow_cursor = true;
    try self.endAction();
    return result;
}

fn replaceLoop(self: *Editor, finder: *search.Finder, replace_text: []const u8, wrap_around: bool, limit: ?usize, t: *Tracked) !ReplaceResult {
    // LiteIDE tracks the start as a line and a column; replacements before
    // it on its line move the column.
    const start_row = self.row;
    var start_column: isize = @intCast(self.col);
    var from = self.cursorOffset();
    if (self.selection()) |range| {
        from = range.start;
        start_column -= @intCast(range.end - range.start);
    }

    var result: ReplaceResult = .{ .replaced = 0 };
    var wrap = wrap_around;
    var found: ?Range = null;
    var matched: std.ArrayList(u8) = .empty;
    defer matched.deinit(self.allocator);
    var replacement: std.ArrayList(u8) = .empty;
    defer replacement.deinit(self.allocator);

    while (true) {
        if (found) |range| {
            result.replaced += 1;
            matched.clearRetainingCapacity();
            try self.rope.appendRange(self.allocator, range.start, range.end, &matched);
            const end_pos = self.posOf(range.end);
            const before_start = end_pos.row == start_row and @as(isize, @intCast(end_pos.col)) < start_column;
            if (before_start) start_column -= @intCast(matched.items.len);
            replacement.clearRetainingCapacity();
            try finder.replacement(matched.items, replace_text, &replacement);
            try self.trackedDelete(t, range.start, range.end);
            from = range.start + replacement.items.len;
            try self.trackedInsert(t, range.start, replacement.items);
            if (before_start) start_column += @intCast(replacement.items.len);
        }
        found = try self.findFrom(finder, from, false);
        if (found == null and wrap) {
            wrap = false;
            found = try self.findFrom(finder, 0, false);
        }
        if (found) |range| {
            if (wrap_around and !wrap) {
                const end_pos = self.posOf(range.end);
                const start_col = @as(isize, @intCast(end_pos.col)) - @as(isize, @intCast(range.end - range.start));
                if (end_pos.row > start_row or (end_pos.row == start_row and start_col >= start_column)) break;
            }
        }
        if (limit) |n| {
            if (result.replaced >= n) {
                if (found) |range| {
                    t.* = .{ .cursor = range.end, .anchor = range.start };
                    result.next = .found;
                } else result.next = .not_found;
                break;
            }
        }
        if (found == null) break;
    }
    return result;
}

/// Matches of the find panel's pattern on one line, as LiteIDE outlines
/// them.
fn findMarks(self: *Editor, line: []const u8, arena: Allocator) ![]const search.Span {
    const finder = self.find_marks orelse return &.{};
    var marks: std.ArrayList(search.Span) = .empty;
    var pos: usize = 0;
    while (try finder.markInLine(line, pos)) |span| {
        try marks.append(arena, span);
        if (span.end <= pos) break;
        pos = span.end;
    }
    return marks.items;
}

// ---------------------------------------------------------------------------
// Movement
// ---------------------------------------------------------------------------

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

fn moveWordRight(self: *Editor) !void {
    const line = try self.loadLine(self.row);
    if (self.col >= line.len) return self.moveRight();
    self.col = text_layout.wordRight(line, self.col);
    self.goal_column = null;
}

fn moveWordLeft(self: *Editor) !void {
    if (self.col == 0) return self.moveLeft();
    self.col = text_layout.wordLeft(try self.loadLine(self.row), self.col);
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

/// LiteIDE's handleHomeKey: to the first non-blank character, or to the start
/// of the line when the cursor is already there or inside the indentation.
fn moveHome(self: *Editor) !void {
    const line = try self.loadLine(self.row);
    var first: usize = 0;
    while (first < line.len and text_layout.isBlank(line[first])) first += 1;
    self.col = if (self.col > 0 and self.col <= first) 0 else first;
    self.goal_column = null;
}

fn moveToLineEnd(self: *Editor) void {
    self.col = self.contentLength(self.row);
    self.goal_column = null;
}

fn scrollBy(self: *Editor, delta: isize) void {
    const max_scroll = self.rope.lineCount() -| self.view_height;
    const target: isize = @as(isize, @intCast(self.scroll_row)) + delta;
    self.scroll_row = @min(max_scroll, @as(usize, @intCast(@max(0, target))));
    self.follow_cursor = false;
}

// ---------------------------------------------------------------------------
// Editing
// ---------------------------------------------------------------------------

/// All text changes go through `insertAt` and `deleteRange`, which record
/// them in the open undo action.
fn insertAt(self: *Editor, offset: usize, text: []const u8) !void {
    if (text.len == 0) return;
    const recording = self.undo.open != null;
    if (recording) try self.undo.reserve();
    const owned: []u8 = if (recording) try self.allocator.dupe(u8, text) else &.{};
    errdefer self.allocator.free(owned);
    try self.replayInsert(offset, text);
    if (recording) self.undo.record(.insert, offset, owned);
}

fn deleteRange(self: *Editor, start: usize, end: usize) !void {
    if (start == end) return;
    const recording = self.undo.open != null;
    var removed: std.ArrayList(u8) = .empty;
    defer removed.deinit(self.allocator);
    if (recording) {
        try self.undo.reserve();
        try removed.ensureTotalCapacityPrecise(self.allocator, end - start);
        try self.rope.appendRange(self.allocator, start, end, &removed);
    }
    const owned: []u8 = if (recording) try removed.toOwnedSlice(self.allocator) else &.{};
    errdefer self.allocator.free(owned);
    try self.replayRemove(start, end);
    if (recording) self.undo.record(.remove, start, owned);
}

fn invalidateHighlight(self: *Editor, row: usize) void {
    self.line_states.shrinkRetainingCapacity(@min(self.line_states.items.len, row));
}

fn markModified(self: *Editor) void {
    self.modified = true;
    self.goal_column = null;
}

/// Inserts text without line breaks at the cursor.
fn insertText(self: *Editor, text: []const u8) !void {
    try self.insertAt(self.cursorOffset(), text);
    self.col += text.len;
    self.markModified();
}

/// LiteIDE's tabText(n): n tabs, or n * tab_width spaces.
fn appendTabText(self: *Editor, out: *std.ArrayList(u8), n: usize) !void {
    switch (self.indent) {
        .tabs => try out.appendNTimes(self.allocator, '\t', n),
        .spaces => try out.appendNTimes(self.allocator, ' ', n * text_layout.tab_width),
    }
}

fn tabText(self: *Editor) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    try self.appendTabText(&text, 1);
    return text.toOwnedSlice(self.allocator);
}

/// Tab inserts one indentation unit at the cursor, wherever it is.
fn insertIndent(self: *Editor) !void {
    const text = try self.tabText();
    defer self.allocator.free(text);
    try self.insertText(text);
}

/// How many bytes LiteIDE's unindent removes from `before` (the text before
/// the cursor, or a line for block unindent read from its start): a tab, a
/// full unit of spaces, or one space.
fn unindentWidth(self: Editor, text: []const u8, from_end: bool) usize {
    if (text.len == 0) return 0;
    const tab_width = text_layout.tab_width;
    const edge = if (from_end) text[text.len - 1] else text[0];
    if (edge == '\t') return 1;
    if (self.indent == .spaces and text.len >= tab_width) {
        const unit = if (from_end) text[text.len - tab_width ..] else text[0..tab_width];
        if (std.mem.allEqual(u8, unit, ' ')) return tab_width;
    }
    return if (edge == ' ') 1 else 0;
}

/// LiteIDE's indentCursor(false), used by Shift+Tab and by Backspace after a
/// space.
fn unindent(self: *Editor) !void {
    const line = try self.loadLine(self.row);
    const count = self.unindentWidth(line[0..self.col], true);
    if (count == 0) return;
    const line_start = self.rope.lineStart(self.row);
    try self.deleteRange(line_start + self.col - count, line_start + self.col);
    self.col -= count;
    self.markModified();
}

/// LiteIDE's indentText with a selection. A selection inside one line that
/// does not start at the line start is replaced (Tab) or deleted (Shift+Tab);
/// otherwise every selected line is indented or unindented at its start.
fn indentSelection(self: *Editor, indent: bool) !void {
    const range = self.selection().?;
    const rows = self.selectedRows();
    if (rows.first == rows.last and range.start != self.rope.lineStart(rows.first)) {
        _ = try self.deleteSelection();
        if (indent) try self.insertIndent();
        return;
    }

    const reset_start = indent and range.start == self.rope.lineStart(rows.first);
    const cursor_at_start = self.cursorOffset() == range.start;
    var t = self.track();
    const tab = try self.tabText();
    defer self.allocator.free(tab);
    for (rows.first..rows.last + 1) |row| {
        const start = self.rope.lineStart(row);
        if (indent) {
            try self.trackedInsert(&t, start, tab);
        } else {
            const count = self.unindentWidth(try self.loadLine(row), false);
            if (count > 0) try self.trackedDelete(&t, start, start + count);
        }
    }
    if (reset_start) {
        // Keep the new indentation of the first line inside the selection.
        if (cursor_at_start) t.cursor = range.start else t.anchor = range.start;
    }
    self.finishTracked(t, true);
    self.markModified();
}

/// LiteIDE's indentEnter: the new line gets the indentation before the
/// cursor (rounded down to whole units), one more unit after a line ending
/// in '{' or '(', and Enter between "{}" or "()" opens an indented empty line.
fn insertNewline(self: *Editor) !void {
    // Without automatic indentation, a plain line break.
    if (!self.options.auto_indent) {
        try self.insertAt(self.cursorOffset(), self.line_ending.bytes());
        self.row += 1;
        self.col = 0;
        self.markModified();
        return;
    }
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
    var col: usize = undefined;
    if (split_pair) {
        try self.appendTabText(&text, 1);
        col = text.items.len - eol.len;
        try text.appendSlice(self.allocator, eol);
        try text.appendSlice(self.allocator, indent.items);
    } else {
        try text.appendSlice(self.allocator, extra.items);
        col = text.items.len - eol.len;
    }
    try self.insertAt(self.cursorOffset(), text.items);
    self.row += 1;
    self.col = col;
    self.markModified();
}

/// Ctrl+Enter: a new line after the current one, indented as by Enter at the
/// end of the line.
fn insertLineAfter(self: *Editor) !void {
    self.anchor = null;
    self.col = self.contentLength(self.row);
    try self.insertNewline();
}

/// Ctrl+Shift+Enter: a new line before the current one. LiteIDE does this by
/// pressing Enter at the end of the previous line; on the first line that
/// would insert after it, so an empty first line is inserted instead.
fn insertLineBefore(self: *Editor) !void {
    self.anchor = null;
    if (self.row > 0) {
        self.row -= 1;
        self.col = self.contentLength(self.row);
        return self.insertNewline();
    }
    try self.insertAt(0, self.line_ending.bytes());
    self.col = 0;
    self.markModified();
}

fn deleteBackward(self: *Editor) !void {
    const line_start = self.rope.lineStart(self.row);
    if (self.col > 0) {
        const line = try self.loadLine(self.row);
        const unit_start = text_layout.prevBoundary(line, self.col);
        try self.deleteRange(line_start + unit_start, line_start + self.col);
        self.col = unit_start;
    } else if (self.row > 0) {
        // Join with the previous line by deleting its line ending.
        const previous_length = self.contentLength(self.row - 1);
        try self.deleteRange(self.contentEnd(self.row - 1), line_start);
        self.row -= 1;
        self.col = previous_length;
    } else {
        return;
    }
    self.markModified();
}

fn deleteForward(self: *Editor) !void {
    const offset = self.cursorOffset();
    if (self.col < self.contentLength(self.row)) {
        const line = try self.loadLine(self.row);
        const unit_end = text_layout.nextBoundary(line, self.col);
        try self.deleteRange(offset, offset + (unit_end - self.col));
    } else if (self.row + 1 < self.rope.lineCount()) {
        // Join with the next line by deleting this line's ending.
        try self.deleteRange(offset, self.rope.lineStart(self.row + 1));
    } else {
        return;
    }
    self.markModified();
}

/// Ctrl+Backspace. LiteIDE deletes back to the previous word start, but
/// when whitespace precedes the cursor only that whitespace.
fn deleteWordBackward(self: *Editor) !void {
    if (try self.deleteSelection()) return;
    if (self.col == 0) return self.deleteBackward();
    const line = try self.loadLine(self.row);
    const target = text_layout.wordLeft(line, self.col);
    var trail: usize = 0;
    while (self.col - trail > target and std.ascii.isWhitespace(line[self.col - trail - 1])) trail += 1;
    const start = if (trail > 0) self.col - trail else target;
    const line_start = self.rope.lineStart(self.row);
    try self.deleteRange(line_start + start, line_start + self.col);
    self.col = start;
    self.markModified();
}

/// Ctrl+Delete: deletes to the next word start.
fn deleteWordForward(self: *Editor) !void {
    if (try self.deleteSelection()) return;
    const line = try self.loadLine(self.row);
    if (self.col >= line.len) return self.deleteForward();
    const end = text_layout.wordRight(line, self.col);
    const line_start = self.rope.lineStart(self.row);
    try self.deleteRange(line_start + self.col, line_start + end);
    self.markModified();
}

// ---------------------------------------------------------------------------
// Clipboard
// ---------------------------------------------------------------------------

fn copy(self: *Editor) !void {
    const range = self.selection() orelse return;
    const clipboard = self.clipboard orelse return;
    try clipboard.setFromRope(self.rope, range.start, range.end);
}

fn cut(self: *Editor) !void {
    if (self.selection() == null) return;
    try self.copy();
    _ = try self.deleteSelection();
}

fn pasteClipboard(self: *Editor) !void {
    const clipboard = self.clipboard orelse return;
    try self.paste(clipboard.text.items);
}

/// LiteIDE's maybeSelectLine without a selection: the cursor line with its
/// line ending, or on the last line, with the preceding line ending.
fn lineRange(self: Editor) Range {
    if (self.row + 1 < self.rope.lineCount()) {
        return .{ .start = self.rope.lineStart(self.row), .end = self.rope.lineStart(self.row + 1) };
    }
    const start = if (self.row > 0) self.contentEnd(self.row - 1) else 0;
    return .{ .start = start, .end = self.rope.len() };
}

/// Ctrl+Ins: copies the selection, or the cursor line; nothing moves.
fn copyLineToClipboard(self: *Editor) !void {
    const range = self.selection() orelse self.lineRange();
    const clipboard = self.clipboard orelse return;
    try clipboard.setFromRope(self.rope, range.start, range.end);
}

/// Shift+Del: cuts the selection, or the cursor line.
fn cutLine(self: *Editor) !void {
    const range = self.selection() orelse self.lineRange();
    if (range.start == range.end) return;
    if (self.clipboard) |clipboard| try clipboard.setFromRope(self.rope, range.start, range.end);
    try self.deleteRange(range.start, range.end);
    self.anchor = null;
    self.setCursor(range.start);
    self.markModified();
}

// ---------------------------------------------------------------------------
// Line commands
// ---------------------------------------------------------------------------

/// Ctrl+Shift+K: deletes the selection, or the cursor line (see `lineRange`).
fn deleteLine(self: *Editor) !void {
    const range = self.selection() orelse self.lineRange();
    if (range.start == range.end) return;
    try self.deleteRange(range.start, range.end);
    self.anchor = null;
    self.setCursor(range.start);
    self.markModified();
}

/// Ctrl+Shift+D: inserts a copy of the selection after it and keeps the
/// original selected; without a selection, copies the line below it and moves
/// the cursor to the copy at the same column.
fn duplicate(self: *Editor) !void {
    if (self.selection()) |range| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        try self.rope.appendRange(self.allocator, range.start, range.end, &text);
        try self.insertAt(range.end, text.items);
        self.select(range.start, range.end);
        self.markModified();
        return;
    }
    const content = try self.dupeLine(self.row);
    defer self.allocator.free(content);
    const text = try std.mem.concat(self.allocator, u8, &.{ self.line_ending.bytes(), content });
    defer self.allocator.free(text);
    try self.insertAt(self.contentEnd(self.row), text);
    self.row += 1;
    self.markModified();
}

/// A copy of line `row` without its line ending; the caller frees it.
fn dupeLine(self: *Editor, row: usize) ![]u8 {
    return self.allocator.dupe(u8, try self.loadLine(row));
}

const Direction = enum { up, down };

/// Ctrl+Alt+Up/Down: copies the selected lines (or the cursor line) above or
/// below them and selects the copy.
fn copyLines(self: *Editor, direction: Direction) !void {
    const rows = self.selectedRows();
    const block_start = self.rope.lineStart(rows.first);
    const block_end = self.contentEnd(rows.last);
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(self.allocator);
    try self.rope.appendRange(self.allocator, block_start, block_end, &block);
    const eol = self.line_ending.bytes();

    const copy_start = switch (direction) {
        .up => block_start,
        .down => block_end + eol.len,
    };
    const text = switch (direction) {
        .up => try std.mem.concat(self.allocator, u8, &.{ block.items, eol }),
        .down => try std.mem.concat(self.allocator, u8, &.{ eol, block.items }),
    };
    defer self.allocator.free(text);
    try self.insertAt(if (direction == .up) block_start else block_end, text);
    self.select(copy_start, copy_start + block.items.len);
    self.markModified();
}

/// Ctrl+Shift+Up/Down: moves the selected lines (or the cursor line) past
/// the neighboring line. The cursor goes to the start of the moved lines;
/// a selection is kept over them.
fn moveLines(self: *Editor, direction: Direction) !void {
    const had_selection = self.selection() != null;
    const rows = self.selectedRows();
    const upper_row, const lower_first, const lower_last = switch (direction) {
        .up => if (rows.first == 0) return else .{ rows.first - 1, rows.first, rows.last },
        .down => if (rows.last + 1 >= self.rope.lineCount()) return else .{ rows.first, rows.last + 1, rows.last + 1 },
    };
    // The text is upper block + separator + lower block; the two swap.
    const upper_last = lower_first - 1;
    const start = self.rope.lineStart(upper_row);
    const end = self.contentEnd(lower_last);

    var upper: std.ArrayList(u8) = .empty;
    defer upper.deinit(self.allocator);
    try self.rope.appendRange(self.allocator, start, self.contentEnd(upper_last), &upper);
    var separator: std.ArrayList(u8) = .empty;
    defer separator.deinit(self.allocator);
    try self.rope.appendRange(self.allocator, self.contentEnd(upper_last), self.rope.lineStart(lower_first), &separator);
    var lower: std.ArrayList(u8) = .empty;
    defer lower.deinit(self.allocator);
    try self.rope.appendRange(self.allocator, self.rope.lineStart(lower_first), end, &lower);

    const text = try std.mem.concat(self.allocator, u8, &.{ lower.items, separator.items, upper.items });
    defer self.allocator.free(text);
    try self.deleteRange(start, end);
    try self.insertAt(start, text);

    const moved_start, const moved_len = switch (direction) {
        .up => .{ start, lower.items.len },
        .down => .{ start + lower.items.len + separator.items.len, upper.items.len },
    };
    if (had_selection) {
        self.select(moved_start + moved_len, moved_start);
    } else {
        self.anchor = null;
        self.setCursor(moved_start);
    }
    self.markModified();
}

/// Ctrl+J: LiteIDE's joinLines. Appends the next line with its indentation
/// replaced by one space, once per selected line break (at least once). The
/// cursor ends after the last joined text.
fn joinLines(self: *Editor) !void {
    const cursor = self.cursorOffset();
    const range = self.selection() orelse Range{ .start = cursor, .end = cursor };
    const first = self.rope.lineOf(range.start);
    const last = self.rope.lineOf(range.end -| 1);
    var count = @max(1, last -| first);
    self.anchor = null;
    self.row = first;
    var changed = false;
    while (count > 0 and self.row + 1 < self.rope.lineCount()) : (count -= 1) {
        const next = try self.dupeLine(self.row + 1);
        defer self.allocator.free(next);
        const rest = std.mem.trimStart(u8, next, &std.ascii.whitespace);
        const text = try std.mem.concat(self.allocator, u8, &.{ " ", rest });
        defer self.allocator.free(text);

        const end = self.contentEnd(self.row);
        try self.deleteRange(end, self.contentEnd(self.row + 1));
        try self.insertAt(end, text);
        self.col = self.contentLength(self.row);
        changed = true;
    }
    if (changed) {
        self.markModified();
    } else {
        self.col = @min(self.col, self.contentLength(self.row));
    }
}

const CommentStyle = struct {
    single: []const u8,
    multi: ?struct { start: []const u8, end: []const u8 },
    after_indent: bool,
    add_space: bool,
};

/// Zig comments go after the indentation with a space, as LiteIDE does for
/// Go; C and C++ comments go at the start of the line, as in its Kate
/// definitions, which also define /* */.
fn commentStyle(language: syntax.Language) ?CommentStyle {
    return switch (language) {
        .plain => null,
        .zig => .{ .single = "//", .multi = null, .after_indent = true, .add_space = true },
        .c, .cpp => .{ .single = "//", .multi = .{ .start = "/*", .end = "*/" }, .after_indent = false, .add_space = false },
    };
}

/// Ctrl+/: Qt Creator's unCommentSelection (AutoComment), as used by LiteIDE.
fn toggleComment(self: *Editor) !void {
    const style = commentStyle(self.language) orelse return;
    const cursor = self.cursorOffset();
    const anchor = if (self.anchor) |a| self.offsetOf(a) else cursor;
    const has_selection = anchor != cursor;
    const anchor_is_start = anchor <= cursor;
    var start = @min(anchor, cursor);
    var end = @max(anchor, cursor);
    const start_row = self.rope.lineOf(start);
    var end_row = self.rope.lineOf(end);
    if (end > start and self.rope.lineStart(end_row) == end) {
        end_row -= 1;
        end = self.contentEnd(end_row);
    }

    var multi_uncomment = false;
    var multi_comment = false;
    if (has_selection) if (style.multi) |multi| {
        const start_text = try self.dupeLine(start_row);
        defer self.allocator.free(start_text);
        var start_pos = start - self.rope.lineStart(start_row);
        const has_leading = std.mem.trim(u8, start_text[0..start_pos], &std.ascii.whitespace).len > 0;
        if (start_pos >= multi.start.len and std.mem.eql(u8, start_text[start_pos - multi.start.len .. start_pos], multi.start)) {
            start_pos -= multi.start.len;
            start -= multi.start.len;
        }
        const has_sel_start = std.mem.startsWith(u8, start_text[start_pos..], multi.start);

        const end_text = try self.dupeLine(end_row);
        defer self.allocator.free(end_text);
        var end_pos = end - self.rope.lineStart(end_row);
        const before_end = try std.mem.replaceOwned(u8, self.allocator, end_text[0..end_pos], style.single, "");
        defer self.allocator.free(before_end);
        const has_trailing = std.mem.trim(u8, before_end, &std.ascii.whitespace).len > 0 and
            std.mem.trim(u8, end_text[end_pos..], &std.ascii.whitespace).len > 0;
        if (std.mem.startsWith(u8, end_text[end_pos..], multi.end)) {
            end_pos += multi.end.len;
            end += multi.end.len;
        }
        const has_sel_end = end_pos >= multi.end.len and std.mem.eql(u8, end_text[end_pos - multi.end.len .. end_pos], multi.end);

        multi_uncomment = has_sel_start and has_sel_end;
        multi_comment = !multi_uncomment and (has_leading or has_trailing);
    };

    var t = self.track();
    var single_uncomment = false;
    if (multi_uncomment) {
        const multi = style.multi.?;
        try self.trackedDelete(&t, end - multi.end.len, end);
        try self.trackedDelete(&t, start, start + multi.start.len);
    } else if (multi_comment) {
        const multi = style.multi.?;
        try self.trackedInsert(&t, end, multi.end);
        try self.trackedInsert(&t, start, multi.start);
    } else {
        single_uncomment = true;
        for (start_row..end_row + 1) |row| {
            const text = std.mem.trim(u8, try self.loadLine(row), &std.ascii.whitespace);
            if (text.len > 0 and !std.mem.startsWith(u8, text, style.single)) {
                single_uncomment = false;
                break;
            }
        }
        if (!has_selection and self.contentLength(self.row) == 0) single_uncomment = false;

        var first_offset: ?usize = null;
        for (start_row..end_row + 1) |row| {
            const line = try self.dupeLine(row);
            defer self.allocator.free(line);
            const line_start = self.rope.lineStart(row);
            if (single_uncomment) {
                var i: usize = 0;
                while (i + style.single.len <= line.len) : (i += 1) {
                    if (std.mem.startsWith(u8, line[i..], style.single)) {
                        var count = style.single.len;
                        if (style.add_space and i + count < line.len and line[i + count] == ' ') count += 1;
                        try self.trackedDelete(&t, line_start + i, line_start + i + count);
                        break;
                    }
                    if (!std.ascii.isWhitespace(line[i])) break;
                }
            } else {
                const first = std.mem.indexOfNone(u8, line, &std.ascii.whitespace) orelse continue;
                var at: usize = 0;
                if (style.after_indent) {
                    at = first;
                    if (first_offset) |limit| at = @min(at, limit);
                }
                if (first_offset == null) first_offset = at;
                const text = if (style.after_indent and style.add_space) "// " else style.single;
                try self.trackedInsert(&t, line_start + at, text);
            }
        }
    }

    if (has_selection and !multi_uncomment and !single_uncomment) {
        // Move the comment markers into the selection.
        const new_start = if (multi_comment) start else self.rope.lineStart(start_row);
        if (anchor_is_start) t.anchor = new_start else t.cursor = new_start;
    }
    self.finishTracked(t, has_selection);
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
    self.anchor = null;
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

/// The cursor's column in characters, as LiteIDE's find status shows it.
pub fn characterColumn(self: *Editor) !usize {
    const line = try self.loadLine(self.row);
    return std.unicode.utf8CountCodepoints(line[0..self.col]) catch self.col;
}

pub fn cursorColumn(self: *Editor) !usize {
    const line = try self.loadLine(self.row);
    return text_layout.columnOf(line, self.col, self.width_method);
}

/// `arena` must stay alive until the frame is rendered: libvaxis keeps
/// pointers to the text of each cell.
pub fn draw(self: *Editor, win: vaxis.Window, arena: Allocator, theme: Theme, focused: bool) !void {
    const line_count = self.rope.lineCount();
    // The mark column is the space after the numbers, or alone without
    // them.
    const gutter_width: u16 = if (self.options.line_numbers)
        @intCast(countDigits(line_count) + 1)
    else if (self.diagnostics.items.len > 0) 1 else 0;
    if (win.width <= gutter_width or win.height == 0) return;
    const text_width = win.width - gutter_width;
    self.view_height = win.height;
    self.gutter_width = gutter_width;
    self.text_area = .{ .x = win.x_off + gutter_width, .y = win.y_off, .width = text_width, .height = win.height };

    const cursor_line = try self.loadLine(self.row);
    const cursor_column = text_layout.columnOf(cursor_line, self.col, self.width_method);
    const cursor_width = text_layout.widthAt(cursor_line, self.col, self.width_method);
    if (self.follow_cursor) self.scrollToShowCursor(cursor_column, cursor_width, win.height, text_width);

    // The scheme's text and line number backgrounds cover the whole view.
    win.fill(.{ .style = theme.text });
    if (gutter_width > 0) win.child(.{ .width = gutter_width }).fill(.{ .style = theme.gutter });

    const selected = self.selection();
    var token_spans: std.ArrayList(syntax.Span) = .empty;
    var screen_row: u16 = 0;
    while (screen_row < win.height) : (screen_row += 1) {
        const row = self.scroll_row + screen_row;
        if (row >= line_count) break;

        if (self.options.line_numbers) {
            const number = try std.fmt.allocPrint(arena, "{d}", .{row + 1});
            _ = win.printSegment(.{ .text = number, .style = theme.gutter }, .{
                .row_offset = screen_row,
                .col_offset = gutter_width - 1 - @as(u16, @intCast(number.len)),
                .wrap = .none,
            });
        }
        if (self.diagnosticAt(row)) |diagnostic| {
            var mark_style = if (diagnostic.is_error) theme.message_error else theme.message_warning;
            mark_style.bg = theme.gutter.bg;
            win.writeCell(gutter_width - 1, screen_row, .{
                .char = .{ .grapheme = "●", .width = 1 },
                .style = mark_style,
            });
        }

        var line: std.ArrayList(u8) = .empty;
        try self.rope.appendRange(arena, self.rope.lineStart(row), self.contentEnd(row), &line);
        // Colors come only from the language server.
        token_spans.clearRetainingCapacity();
        try self.tokenSpans(row, &token_spans, arena);
        const text_win = win.child(.{ .x_off = gutter_width, .y_off = screen_row, .height = 1 });
        const line_selection: ?LineSelection = if (selected) |range| blk: {
            const line_start = self.rope.lineStart(row);
            const content_end = line_start + line.items.len;
            const line_end = if (row + 1 < line_count) self.rope.lineStart(row + 1) else content_end;
            if (range.end <= line_start or range.start >= line_end) break :blk null;
            break :blk .{
                .start = @max(range.start, line_start) - line_start,
                .end = @min(range.end, content_end) - line_start,
                .line_ending = range.end > content_end and row + 1 < line_count,
            };
        } else null;
        const marks = try self.findMarks(line.items, arena);
        drawLine(text_win, line.items, token_spans.items, marks, line_selection, self.scroll_column, self.width_method, theme);
    }

    const cursor_visible = self.row >= self.scroll_row and self.row < self.scroll_row + win.height and
        cursor_column >= self.scroll_column and cursor_column < self.scroll_column + text_width;
    if (focused and cursor_visible) {
        // QPlainTextEdit draws a block cursor in overwrite mode.
        if (self.overwrite) win.setCursorShape(.block);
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

/// The selected part of one line, in bytes of its content; `line_ending`
/// when the selection continues past the end of the line.
const LineSelection = struct { start: usize, end: usize, line_ending: bool };

fn selectedStyle(style: vaxis.Style, theme: Theme) vaxis.Style {
    var result = style;
    if (theme.selection.fg != .default) result.fg = theme.selection.fg;
    if (theme.selection.bg != .default) result.bg = theme.selection.bg;
    if (theme.selection.reverse) result.reverse = true;
    return result;
}

fn markedStyle(style: vaxis.Style, theme: Theme) vaxis.Style {
    var result = style;
    const mark = theme.find_match;
    if (mark.ul_style != .off) {
        result.ul_style = mark.ul_style;
        result.ul = mark.ul;
    }
    if (mark.bg != .default) result.bg = mark.bg;
    return result;
}

/// Draws one line into a one-row window, skipping the first `scroll_column`
/// columns. Units cut by the left or right edge are drawn as spaces.
/// `spans` must be sorted and non-overlapping.
fn drawLine(
    win: vaxis.Window,
    line: []const u8,
    spans: []const syntax.Span,
    marks: []const search.Span,
    line_selection: ?LineSelection,
    scroll_column: usize,
    method: text_layout.WidthMethod,
    theme: Theme,
) void {
    var column: usize = 0;
    var span_index: usize = 0;
    var mark_index: usize = 0;
    var units = text_layout.UnitIterator.init(line);
    while (units.next()) |unit| {
        const width = unit.width(line, column, method);
        defer column += width;

        while (span_index < spans.len and spans[span_index].end <= unit.start) span_index += 1;
        var style: vaxis.Style = if (span_index < spans.len and spans[span_index].start <= unit.start)
            theme.syntax.get(spans[span_index].category)
        else
            theme.text;
        var special = theme.special_char;
        while (mark_index < marks.len and marks[mark_index].end <= unit.start) mark_index += 1;
        if (mark_index < marks.len and marks[mark_index].start <= unit.start) {
            style = markedStyle(style, theme);
            special = markedStyle(special, theme);
        }
        if (line_selection) |sel| {
            if (unit.start >= sel.start and unit.start < sel.end) {
                style = selectedStyle(style, theme);
                special = selectedStyle(special, theme);
            }
        }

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
            .control => drawAscii(win, text_layout.controlText(line[unit.start]), column, scroll_column, special),
            .invalid => drawAscii(win, text_layout.invalidText(line[unit.start]), column, scroll_column, special),
        }
    }
    // A selected line ending shows as one selected cell after the text.
    if (line_selection) |sel| {
        if (sel.line_ending) fillSpaces(win, column, 1, scroll_column, selectedStyle(.{}, theme));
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

fn mouseEvent(col: i32, row: i32, kind: mouse.Kind, clicks: u8) mouse.Event {
    return .{ .col = col, .row = row, .button = .left, .kind = kind, .clicks = clicks };
}

test "the mouse places the cursor and selects by characters, words and lines" {
    var editor = try editorWithText("one two three\nfour\tfive\nsix");
    defer editor.deinit();
    // Text at column 12 of the screen, after a 2-column gutter.
    editor.text_area = .{ .x = 12, .y = 3, .width = 30, .height = 5 };
    editor.gutter_width = 2;

    // A click on the right half of a character lands after it.
    _ = try editor.handleMouse(mouseEvent(14, 3, .press, 1), false);
    try expectCursor(&editor, 0, 2);
    _ = try editor.handleMouse(mouseEvent(14, 3, .release, 1), true);
    // A tab is one character as wide as its columns.
    _ = try editor.handleMouse(mouseEvent(18, 4, .press, 1), false);
    try expectCursor(&editor, 1, 5);
    _ = try editor.handleMouse(mouseEvent(17, 4, .press, 1), false);
    try expectCursor(&editor, 1, 4);

    // Dragging by characters, then past the last line.
    _ = try editor.handleMouse(mouseEvent(16, 3, .press, 1), false);
    _ = try editor.handleMouse(mouseEvent(13, 4, .drag, 1), true);
    try expectSelection(&editor, 4, 15);
    _ = try editor.handleMouse(mouseEvent(40, 9, .drag, 1), true);
    try expectSelection(&editor, 4, 27);
    _ = try editor.handleMouse(mouseEvent(40, 9, .release, 1), true);

    // A double click selects a word, and dragging extends by words.
    _ = try editor.handleMouse(mouseEvent(17, 3, .press, 2), false);
    try expectSelection(&editor, 4, 7);
    _ = try editor.handleMouse(mouseEvent(21, 3, .drag, 2), true);
    try expectSelection(&editor, 4, 13);
    _ = try editor.handleMouse(mouseEvent(12, 3, .drag, 2), true);
    try testing.expectEqual(@as(usize, 0), editor.offsetOf(editor.cursorPos()));
    try expectSelection(&editor, 0, 7);

    // A triple click, and a press on the line numbers, select the line
    // with its line ending.
    _ = try editor.handleMouse(mouseEvent(13, 4, .press, 3), false);
    try expectSelection(&editor, 14, 24);
    _ = try editor.handleMouse(mouseEvent(10, 3, .press, 1), false);
    try expectSelection(&editor, 0, 14);
    _ = try editor.handleMouse(mouseEvent(10, 5, .drag, 1), true);
    try expectSelection(&editor, 0, 27);

    // Shift extends from the cursor.
    _ = try editor.handleMouse(mouseEvent(12, 3, .press, 1), false);
    _ = try editor.handleMouse(mouseEvent(12, 3, .release, 1), true);
    var shifted = mouseEvent(15, 3, .press, 1);
    shifted.shift = true;
    _ = try editor.handleMouse(shifted, false);
    try expectSelection(&editor, 0, 3);
}

test "right press, ctrl+click and the wheel" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..40) |i| try text.print(testing.allocator, "line {d}\n", .{i});
    var editor = try editorWithText(text.items);
    defer editor.deinit();
    editor.text_area = .{ .x = 2, .y = 0, .width = 20, .height = 10 };
    editor.gutter_width = 2;

    // A right press inside the selection keeps it.
    editor.select(0, 4);
    var right = mouseEvent(3, 0, .press, 1);
    right.button = .right;
    try testing.expectEqual(MouseAction.context_menu, try editor.handleMouse(right, false));
    try expectSelection(&editor, 0, 4);
    // Outside it the cursor moves there.
    right.row = 2;
    try testing.expectEqual(MouseAction.context_menu, try editor.handleMouse(right, false));
    try testing.expect(editor.selection() == null);
    try expectCursor(&editor, 2, 1);

    // Ctrl+click asks for the definition; not after a drag.
    var ctrl = mouseEvent(4, 1, .press, 1);
    ctrl.ctrl = true;
    _ = try editor.handleMouse(ctrl, false);
    ctrl.kind = .release;
    try testing.expectEqual(MouseAction.go_to_definition, try editor.handleMouse(ctrl, true));
    ctrl.kind = .press;
    _ = try editor.handleMouse(ctrl, false);
    ctrl.kind = .drag;
    ctrl.col = 6;
    _ = try editor.handleMouse(ctrl, true);
    ctrl.kind = .release;
    try testing.expectEqual(MouseAction.none, try editor.handleMouse(ctrl, true));

    // The wheel scrolls three lines without moving the cursor.
    var wheel = mouseEvent(4, 1, .press, 1);
    wheel.button = .wheel_down;
    _ = try editor.handleMouse(wheel, false);
    try testing.expectEqual(@as(usize, 3), editor.scroll_row);
    try expectCursor(&editor, 1, 4);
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
    // LiteIDE leaves the copy selected.
    try testing.expectEqual(Range{ .start = 14, .end = 19 }, editor.selection().?);

    // Deleting the last line removes the preceding line ending.
    editor.anchor = null;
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

fn expectSelection(editor: *Editor, start: usize, end: usize) !void {
    const range = editor.selection() orelse return error.TestExpectedSelection;
    try testing.expectEqual(start, range.start);
    try testing.expectEqual(end, range.end);
}

test "shift+movement selects; typing replaces; left/right collapse" {
    var editor = try editorWithText("hello world\nsecond");
    defer editor.deinit();
    for (0..5) |_| try press(&editor, Key.right, .{ .shift = true });
    try expectSelection(&editor, 0, 5);
    try press(&editor, Key.left, .{});
    try expectCursor(&editor, 0, 0);
    try testing.expect(editor.selection() == null);

    try press(&editor, Key.end, .{ .shift = true });
    try expectSelection(&editor, 0, 11);
    try press(&editor, Key.right, .{});
    try expectCursor(&editor, 0, 11);

    try press(&editor, Key.down, .{ .shift = true });
    try expectSelection(&editor, 11, 18);
    try editor.handleKey(.{ .codepoint = 'X', .text = "X" });
    try expectText(&editor, "hello worldX");

    try press(&editor, Key.home, .{ .ctrl = true, .shift = true });
    try press(&editor, Key.backspace, .{});
    try expectText(&editor, "");
}

test "ctrl+a, copy, cut and paste" {
    var clipboard: Clipboard = .init(testing.allocator);
    defer clipboard.deinit();
    var editor = try editorWithText("one\r\ntwo");
    defer editor.deinit();
    editor.clipboard = &clipboard;

    try press(&editor, 'a', .{ .ctrl = true });
    try press(&editor, 'c', .{ .ctrl = true });
    try testing.expectEqualStrings("one\r\ntwo", clipboard.text.items);
    try testing.expect(clipboard.system_pending);

    try press(&editor, Key.end, .{});
    try press(&editor, 'v', .{ .ctrl = true });
    try expectText(&editor, "one\r\ntwoone\r\ntwo");
    try expectCursor(&editor, 2, 3);

    try press(&editor, Key.home, .{ .shift = true });
    try press(&editor, 'x', .{ .ctrl = true });
    try testing.expectEqualStrings("two", clipboard.text.items);
    try expectText(&editor, "one\r\ntwoone\r\n");

    // Pasting over a selection replaces it.
    try press(&editor, Key.up, .{ .shift = true });
    try press(&editor, Key.insert, .{ .shift = true });
    try expectText(&editor, "one\r\ntwo");
}

test "ctrl+ins copies the line, shift+del cuts it" {
    var clipboard: Clipboard = .init(testing.allocator);
    defer clipboard.deinit();
    var editor = try editorWithText("a\nbb\nccc");
    defer editor.deinit();
    editor.clipboard = &clipboard;
    editor.row = 1;
    editor.col = 1;

    try press(&editor, Key.insert, .{ .ctrl = true });
    try testing.expectEqualStrings("bb\n", clipboard.text.items);
    try expectCursor(&editor, 1, 1);

    try press(&editor, Key.delete, .{ .shift = true });
    try expectText(&editor, "a\nccc");
    try expectCursor(&editor, 1, 0);

    // On the last line the preceding line ending goes with it.
    try press(&editor, Key.delete, .{ .shift = true });
    try testing.expectEqualStrings("\nccc", clipboard.text.items);
    try expectText(&editor, "a");
}

test "word movement and deletion follow Qt's word boundaries" {
    var editor = try editorWithText("foo.bar(baz)  qux\nnext");
    defer editor.deinit();
    const stops = [_]usize{ 3, 4, 7, 8, 11, 14, 17 };
    for (stops) |stop| {
        try press(&editor, Key.right, .{ .ctrl = true });
        try testing.expectEqual(stop, editor.col);
    }
    try press(&editor, Key.right, .{ .ctrl = true });
    try expectCursor(&editor, 1, 0);
    try press(&editor, Key.left, .{ .ctrl = true });
    try expectCursor(&editor, 0, 17);
    const back = [_]usize{ 14, 11, 8, 7, 4, 3, 0 };
    for (back) |stop| {
        try press(&editor, Key.left, .{ .ctrl = true });
        try testing.expectEqual(stop, editor.col);
    }

    var words = try editorWithText("foo  bar");
    defer words.deinit();
    words.moveToLineEnd();
    try press(&words, Key.backspace, .{ .ctrl = true });
    try expectText(&words, "foo  ");
    // Whitespace before the cursor goes on its own.
    try press(&words, Key.backspace, .{ .ctrl = true });
    try expectText(&words, "foo");
    words.col = 0;
    try press(&words, Key.delete, .{ .ctrl = true });
    try expectText(&words, "");
}

test "tab and shift+tab on a multi-line selection" {
    var editor = try editorWithText("a\n  b\nc");
    defer editor.deinit();
    try press(&editor, Key.down, .{ .shift = true });
    try press(&editor, Key.down, .{ .shift = true });
    try press(&editor, Key.tab, .{});
    // The last line is not touched: the selection ends at its start.
    try expectText(&editor, "    a\n      b\nc");
    try expectSelection(&editor, 0, 14);

    try press(&editor, Key.tab, .{ .shift = true });
    try expectText(&editor, "a\n  b\nc");
    try press(&editor, Key.tab, .{ .shift = true });
    try expectText(&editor, "a\n b\nc");

    // Inside one line, Tab replaces the selection.
    var single = try editorWithText("abc");
    defer single.deinit();
    single.col = 1;
    try press(&single, Key.right, .{ .shift = true });
    try press(&single, Key.tab, .{});
    try expectText(&single, "a    c");
}

test "ctrl+/ on a selection" {
    var editor = try editorWithText("    a\n      b\n\n  c");
    defer editor.deinit();
    editor.language = .zig;
    try press(&editor, 'a', .{ .ctrl = true });
    try press(&editor, '/', .{ .ctrl = true });
    // Lines indented deeper than the first get the marker at its column.
    try expectText(&editor, "    // a\n    //   b\n\n  // c");
    try expectSelection(&editor, 0, editor.rope.len());
    try press(&editor, '/', .{ .ctrl = true });
    try expectText(&editor, "    a\n      b\n\n  c");

    // C: a selection inside a line becomes a block comment.
    var c_editor = try editorWithText("int x = 1;");
    defer c_editor.deinit();
    c_editor.language = .c;
    c_editor.col = 4;
    try press(&c_editor, Key.right, .{ .shift = true });
    try press(&c_editor, '/', .{ .ctrl = true });
    try expectText(&c_editor, "int /*x*/ = 1;");
    // As in Qt, the cursor at the insertion point of "*/" stays before it.
    try expectSelection(&c_editor, 4, 7);
    try press(&c_editor, '/', .{ .ctrl = true });
    try expectText(&c_editor, "int x = 1;");
}

test "moving and joining selected lines" {
    var editor = try editorWithText("1\n2\n3\n4");
    defer editor.deinit();
    editor.row = 1;
    try press(&editor, Key.down, .{ .shift = true });
    try press(&editor, Key.right, .{ .shift = true });
    try press(&editor, Key.up, .{ .ctrl = true, .shift = true });
    try expectText(&editor, "2\n3\n1\n4");
    try expectSelection(&editor, 0, 3);
    try press(&editor, Key.down, .{ .ctrl = true, .shift = true });
    try press(&editor, Key.down, .{ .ctrl = true, .shift = true });
    try expectText(&editor, "1\n4\n2\n3");

    try press(&editor, 'j', .{ .ctrl = true });
    try expectText(&editor, "1\n4\n2 3");
    try testing.expect(editor.selection() == null);
}

test "duplicate keeps the original selection" {
    var editor = try editorWithText("abc");
    defer editor.deinit();
    try press(&editor, Key.right, .{ .shift = true });
    try press(&editor, Key.right, .{ .shift = true });
    try press(&editor, 'd', .{ .ctrl = true, .shift = true });
    try expectText(&editor, "ababc");
    try expectSelection(&editor, 0, 2);
}

fn typeText(editor: *Editor, text: []const u8) !void {
    for (text) |*c| try editor.handleKey(.{ .codepoint = c.*, .text = c[0..1] });
}

test "undo/redo: typing is one step, Enter is its own step" {
    var editor = try editorWithText("");
    defer editor.deinit();
    try typeText(&editor, "abc");
    try press(&editor, Key.enter, .{});
    try typeText(&editor, "de");
    try expectText(&editor, "abc\nde");
    try testing.expect(editor.modified);

    try press(&editor, 'z', .{ .ctrl = true });
    try expectText(&editor, "abc\n");
    try expectCursor(&editor, 1, 0);
    try press(&editor, 'z', .{ .ctrl = true });
    try expectText(&editor, "abc");
    try press(&editor, 'z', .{ .ctrl = true });
    try expectText(&editor, "");
    try expectCursor(&editor, 0, 0);
    try testing.expect(!editor.modified);
    try press(&editor, 'z', .{ .ctrl = true });
    try expectText(&editor, "");

    try press(&editor, 'y', .{ .ctrl = true });
    try expectText(&editor, "abc");
    try expectCursor(&editor, 0, 3);
    try press(&editor, 'z', .{ .ctrl = true, .shift = true });
    try press(&editor, 'y', .{ .ctrl = true });
    try expectText(&editor, "abc\nde");
    try expectCursor(&editor, 1, 2);
}

test "undo restores the cursor of a line command and the saved state" {
    var editor = try editorWithText("one\ntwo");
    defer editor.deinit();
    editor.row = 1;
    editor.col = 2;
    try press(&editor, Key.up, .{ .ctrl = true, .shift = true });
    try expectText(&editor, "two\none");
    try press(&editor, 'z', .{ .ctrl = true });
    try expectText(&editor, "one\ntwo");
    try expectCursor(&editor, 1, 2);
    try testing.expect(!editor.modified);

    try press(&editor, 'y', .{ .ctrl = true });
    editor.undo.markSaved();
    editor.modified = false;
    try press(&editor, 'z', .{ .ctrl = true });
    try testing.expect(editor.modified);
    try press(&editor, 'y', .{ .ctrl = true });
    try testing.expect(!editor.modified);
}

test "backspaces merge after an edit; undo puts the cursor after the restored text" {
    var editor = try editorWithText("hello");
    defer editor.deinit();
    editor.moveToLineEnd();
    try typeText(&editor, "!");
    for (0..4) |_| try press(&editor, Key.backspace, .{});
    try expectText(&editor, "he");
    try press(&editor, 'z', .{ .ctrl = true });
    try expectText(&editor, "hello!");
    try expectCursor(&editor, 0, 6);
    try press(&editor, 'z', .{ .ctrl = true });
    try expectText(&editor, "hello");
}

test "replacing a selection by typing, and paste, are one step each" {
    var clipboard: Clipboard = .init(testing.allocator);
    defer clipboard.deinit();
    var editor = try editorWithText("abc");
    defer editor.deinit();
    editor.clipboard = &clipboard;
    try press(&editor, 'a', .{ .ctrl = true });
    try press(&editor, 'c', .{ .ctrl = true });
    try typeText(&editor, "x");
    try expectText(&editor, "x");
    try editor.paste("1\n2");
    try expectText(&editor, "x1\n2");
    try press(&editor, 'z', .{ .ctrl = true });
    try expectText(&editor, "x");
    try press(&editor, 'z', .{ .ctrl = true });
    try expectText(&editor, "abc");
    try expectCursor(&editor, 0, 3);
}

fn testFinder(text: []const u8, options: struct { word: bool = false, case: bool = true, regex: bool = false }) !search.Finder {
    var diagnostic: @import("Regex.zig").Diagnostic = .{};
    return search.Finder.init(testing.allocator, .{ .text = text, .match_word = options.word, .match_case = options.case, .regex = options.regex }, &diagnostic);
}

test "find next and previous select matches and wrap around" {
    var editor = try editorWithText("foo bar\nbar foo\n");
    defer editor.deinit();
    var finder = try testFinder("foo", .{});
    defer finder.deinit();

    try testing.expectEqual(@as(?Pos, .{ .row = 0, .col = 3 }), try editor.findNext(&finder, false, true));
    try testing.expectEqual(@as(?Pos, .{ .row = 1, .col = 7 }), try editor.findNext(&finder, false, true));
    try expectSelection(&editor, 12, 15);
    // Wraps to the first line.
    try testing.expectEqual(@as(?Pos, .{ .row = 0, .col = 3 }), try editor.findNext(&finder, false, true));
    try testing.expectEqual(@as(?Pos, null), try editor.findNext(&finder, true, false));
    try testing.expectEqual(@as(?Pos, .{ .row = 1, .col = 7 }), try editor.findNext(&finder, true, true));
    try expectCursor(&editor, 1, 7);
    try testing.expectEqual(@as(?Pos, .{ .row = 0, .col = 3 }), try editor.findNext(&finder, true, true));
}

test "find seeds from the selection or the word under the cursor" {
    var editor = try editorWithText("const foo_bar = a.b;");
    defer editor.deinit();
    var seed: std.ArrayList(u8) = .empty;
    defer seed.deinit(testing.allocator);
    editor.col = 8;
    try editor.findSeed(&seed);
    try testing.expectEqualStrings("foo_bar", seed.items);
    seed.clearRetainingCapacity();
    editor.col = 17;
    try editor.findSeed(&seed);
    try testing.expectEqualStrings("a", seed.items);
    seed.clearRetainingCapacity();
    editor.col = 20;
    try editor.findSeed(&seed);
    try testing.expectEqualStrings("", seed.items);
    seed.clearRetainingCapacity();
    editor.select(0, 5);
    try editor.findSeed(&seed);
    try testing.expectEqualStrings("const", seed.items);
}

test "replace one replaces the match at the selection and selects the next" {
    var editor = try editorWithText("a x a x a");
    defer editor.deinit();
    var finder = try testFinder("a", .{});
    defer finder.deinit();
    _ = try editor.findNext(&finder, false, true);
    try expectSelection(&editor, 0, 1);
    const result = try editor.replace(&finder, "bb", true, 1);
    try testing.expectEqual(1, result.replaced);
    try expectText(&editor, "bb x a x a");
    try expectSelection(&editor, 5, 6);
    try press(&editor, 'z', .{ .ctrl = true });
    try expectText(&editor, "a x a x a");
}

test "replace all wraps around to where it started and is one undo step" {
    var editor = try editorWithText("ab ab\nab");
    defer editor.deinit();
    var finder = try testFinder("(a)(b)", .{ .regex = true });
    defer finder.deinit();
    editor.col = 3;
    const result = try editor.replace(&finder, "\\2\\1", true, null);
    try testing.expectEqual(3, result.replaced);
    try expectText(&editor, "ba ba\nba");
    // Text inserted at the cursor pushes it along, as in QTextCursor.
    try expectCursor(&editor, 0, 5);
    try press(&editor, 'z', .{ .ctrl = true });
    try expectText(&editor, "ab ab\nab");

    var word = try testFinder("ab", .{ .word = true, .case = false });
    defer word.deinit();
    var other = try editorWithText("AB abc ab_ ab");
    defer other.deinit();
    const r = try other.replace(&word, "x", false, null);
    try testing.expectEqual(3, r.replaced);
    try expectText(&other, "x abc x_ x");
}

test "navigation state follows LiteEditorWidgetBase::slotCursorPositionChanged" {
    var editor = try editorWithText("a\nb\nc\nd\ne\n");
    defer editor.deinit();
    // The first change remembers the position, the next on another line
    // hands it over.
    try testing.expectEqual(null, editor.takeNavigationState());
    try editor.goTo(2, 0);
    const first = editor.takeNavigationState().?;
    try testing.expectEqual(0, first.row);
    // No change, nothing to report.
    try testing.expectEqual(null, editor.takeNavigationState());
    try editor.goTo(3, 0);
    try testing.expectEqual(null, editor.takeNavigationState());
    // Same line as the last report: still waiting.
    try editor.goTo(2, 0);
    try testing.expectEqual(null, editor.takeNavigationState());
    try editor.goTo(4, 0);
    try testing.expectEqual(3, editor.takeNavigationState().?.row);

    try editor.restoreViewState(.{ .row = 9, .col = 5, .scroll_row = 9 });
    try testing.expectEqual(5, editor.row);
    try testing.expectEqual(0, editor.col);
    try testing.expectEqual(null, editor.takeNavigationState());
    try editor.goTo(1, 0);
    try testing.expectEqual(5, editor.takeNavigationState().?.row);
}

test "reload applies the file's changes as one undo step and keeps the view" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "one\ntwo\nthree\nfour\n" });
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/a.zig", .{tmp.sub_path});
    defer testing.allocator.free(path);

    var editor = try Editor.init(testing.allocator);
    defer editor.deinit();
    try editor.open(io, path);
    const loaded = editor.disk.?;
    try testing.expectEqual(hashRope(editor.rope), loaded.hash);
    try testing.expectEqual(loaded.hash, try hashFile(io, path));
    try editor.goTo(2, 3);

    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "one\n2\nthree!\nfour\n" });
    try editor.reload(io);
    try expectText(&editor, "one\n2\nthree!\nfour\n");
    try testing.expect(!editor.modified);
    try testing.expectEqual(2, editor.row);
    try testing.expectEqual(3, editor.col);
    try testing.expectEqual(try hashFile(io, path), editor.disk.?.hash);

    // Undo brings the old text back in one step; it differs from the file.
    try editor.undoRedo(.undo);
    try expectText(&editor, "one\ntwo\nthree\nfour\n");
    try testing.expect(editor.modified);
}

fn zigEditor(text: []const u8) !Editor {
    var editor = try editorWithText(text);
    editor.language = .zig;
    return editor;
}

test "brackets and quotes complete as in LiteEditorWidgetBase" {
    {
        var editor = try zigEditor("");
        defer editor.deinit();
        try typeText(&editor, "f(");
        try expectText(&editor, "f()");
        try expectCursor(&editor, 0, 2);
        // The closing bracket typed next steps over the inserted one.
        try typeText(&editor, ")");
        try expectText(&editor, "f()");
        try expectCursor(&editor, 0, 3);
        // The pair is one undo step.
        try editor.undoRedo(.undo);
        try expectText(&editor, "f");
    }
    {
        // Before a letter or digit, nothing is added.
        var editor = try zigEditor("x");
        defer editor.deinit();
        try typeText(&editor, "(");
        try expectText(&editor, "(x");
    }
    {
        // Typing the opening bracket that fixes a stray closing one adds
        // no partner.
        var editor = try zigEditor("foo)");
        defer editor.deinit();
        editor.col = 3;
        try typeText(&editor, "(");
        try expectText(&editor, "foo()");
        // A ')' there now matches, so it is stepped over.
        try typeText(&editor, ")");
        try expectText(&editor, "foo()");
        try expectCursor(&editor, 0, 5);
    }
    {
        // Quotes: a pair, then the closing quote is stepped over at the end
        // of the string.
        var editor = try zigEditor("");
        defer editor.deinit();
        try typeText(&editor, "\"a");
        try expectText(&editor, "\"a\"");
        try typeText(&editor, "\"");
        try expectText(&editor, "\"a\"");
        try expectCursor(&editor, 0, 3);
        // Inside a string or comment nothing is added.
        try typeText(&editor, " // (");
        try expectText(&editor, "\"a\" // (");
    }
    {
        // After a backslash in a string the quote is typed.
        var editor = try zigEditor("\"a\\\"");
        defer editor.deinit();
        editor.col = 3;
        try typeText(&editor, "\"");
        try expectText(&editor, "\"a\\\"\"");
    }
    {
        // Between letters a quote is typed as it is.
        var editor = try zigEditor("ab");
        defer editor.deinit();
        editor.col = 1;
        try typeText(&editor, "'");
        try expectText(&editor, "a'b");
    }
}

test "backspace deletes an empty pair (autoBackspace)" {
    var editor = try zigEditor("");
    defer editor.deinit();
    try typeText(&editor, "x = [");
    try expectText(&editor, "x = []");
    try press(&editor, Key.backspace, .{});
    try expectText(&editor, "x = ");
    try typeText(&editor, "\"");
    try expectText(&editor, "x = \"\"");
    try press(&editor, Key.backspace, .{});
    try expectText(&editor, "x = ");
    // A closing bracket that balances another opening one stays.
    var unbalanced = try zigEditor("(()");
    defer unbalanced.deinit();
    unbalanced.col = 2;
    try press(&unbalanced, Key.backspace, .{});
    try expectText(&unbalanced, "()");
}

test "plain text uses BaseTextLexer" {
    var editor = try editorWithText("");
    defer editor.deinit();
    // A quote at the end of the line pairs even after a letter; the
    // letters typed next go between the quotes, and '(' before a quote
    // pairs too.
    try typeText(&editor, "it's (");
    try expectText(&editor, "it's ()'");
}

test "overwrite mode replaces the character under the cursor" {
    var editor = try editorWithText("abc\nd");
    defer editor.deinit();
    try press(&editor, Key.insert, .{});
    try testing.expect(editor.overwrite);
    try typeText(&editor, "XY");
    try expectText(&editor, "XYc\nd");
    // Not the line break.
    try typeText(&editor, "ZW");
    try expectText(&editor, "XYZW\nd");
    try press(&editor, Key.insert, .{});
    try testing.expect(!editor.overwrite);
}

test "language server changes are recorded with both column units" {
    var editor = try editorWithText("aé\nb");
    defer editor.deinit();
    editor.lsp.uri = try testing.allocator.dupe(u8, "file:///x");
    editor.row = 0;
    editor.col = 3;
    try typeText(&editor, "x");
    try editor.handleKey(.{ .codepoint = Key.backspace });
    try testing.expectEqual(2, editor.lsp.changes.items.len);
    const insert = editor.lsp.changes.items[0];
    try testing.expectEqual(3, insert.start.byte);
    try testing.expectEqual(2, insert.start.utf16);
    try testing.expectEqualStrings("x", insert.text);
    const delete = editor.lsp.changes.items[1];
    try testing.expectEqual(3, delete.start.byte);
    try testing.expectEqual(4, delete.end.byte);
    try testing.expectEqual(3, delete.end.utf16);
    try testing.expectEqualStrings("", delete.text);
    try testing.expectEqual(2, editor.version);
}

fn categoryForTest(_: void, token_type: u32, _: u32) ?syntax.Category {
    return if (token_type == 0) .keyword else .string;
}

test "semantic tokens decode and follow edits" {
    var editor = try editorWithText("const s = \"é\";\nconst t = 1;");
    defer editor.deinit();
    // UTF-16 columns: "é" is one unit but two bytes.
    const data = [_]u32{ 0, 0, 5, 0, 0, 0, 10, 3, 1, 0, 1, 0, 5, 0, 0 };
    try editor.setSemanticTokens(&data, true, {}, categoryForTest);
    const tokens = editor.semantic_tokens.items;
    try testing.expectEqual(3, tokens.len);
    try testing.expectEqual(SemanticToken{ .row = 0, .start = 10, .end = 14, .category = .string }, tokens[1]);
    try testing.expectEqual(SemanticToken{ .row = 1, .start = 0, .end = 5, .category = .keyword }, tokens[2]);

    // A new line before the string moves it and the next line's token.
    editor.row = 0;
    editor.col = 6;
    try editor.handleKey(.{ .codepoint = Key.enter });
    try testing.expectEqual(SemanticToken{ .row = 0, .start = 0, .end = 5, .category = .keyword }, editor.semantic_tokens.items[0]);
    try testing.expectEqual(1, editor.semantic_tokens.items[1].row);
    try testing.expectEqual(2, editor.semantic_tokens.items[2].row);
    // Typing inside a token grows it; deleting the line break joins back.
    try editor.undoRedo(.undo);
    try testing.expectEqual(SemanticToken{ .row = 0, .start = 10, .end = 14, .category = .string }, editor.semantic_tokens.items[1]);
    try testing.expectEqual(1, editor.semantic_tokens.items[2].row);
    editor.row = 0;
    editor.col = 2;
    try typeText(&editor, "nn");
    try testing.expectEqual(SemanticToken{ .row = 0, .start = 0, .end = 7, .category = .keyword }, editor.semantic_tokens.items[0]);
    try testing.expectEqual(12, editor.semantic_tokens.items[1].start);
}

test "utf16 helpers" {
    try testing.expectEqual(4, utf16Length("aé😀"));
    try testing.expectEqual(3, byteOfUtf16("aé😀", 2));
    try testing.expectEqual(7, byteOfUtf16("aé😀", 4));
    try testing.expectEqual(7, byteOfUtf16("aé😀", 9));
}

test "diagnostics follow inserted and deleted lines" {
    var editor = try editorWithText("a\nb\nc\nd");
    defer editor.deinit();
    var marks = [_]Diagnostic{
        .{ .row = 3, .is_error = false, .message = try testing.allocator.dupe(u8, "w") },
        .{ .row = 1, .is_error = false, .message = try testing.allocator.dupe(u8, "w1") },
        .{ .row = 1, .is_error = true, .message = try testing.allocator.dupe(u8, "e1") },
        .{ .row = 9, .is_error = true, .message = try testing.allocator.dupe(u8, "past") },
    };
    try editor.setDiagnostics(&marks);
    try testing.expectEqualStrings("e1", editor.diagnosticAt(1).?.message);
    try testing.expectEqual(null, editor.diagnosticAt(0));
    try testing.expectEqualStrings("past", editor.diagnosticAt(3).?.message);

    // A line break at the start of line 1 moves its marks down.
    try editor.goTo(1, 0);
    try editor.insertText("\n");
    try testing.expectEqual(null, editor.diagnosticAt(1));
    try testing.expectEqualStrings("e1", editor.diagnosticAt(2).?.message);
    try testing.expectEqualStrings("past", editor.diagnosticAt(4).?.message);

    // Deleting lines 1 and 2 drops line 1's marks; line 2 joins line 0.
    try editor.goTo(2, 0);
    editor.anchor = .{ .row = 0, .col = 1 };
    _ = try editor.deleteSelection();
    try testing.expectEqualStrings("e1", editor.diagnosticAt(0).?.message);
    try testing.expectEqualStrings("past", editor.diagnosticAt(2).?.message);
}
