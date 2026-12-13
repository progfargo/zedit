//! LiteIDE's Quick Open popup with two of its filters:
//!
//! - Go to File (QuickOpenFiles, Ctrl+P, no symbol): the open files, sorted,
//!   then the files FindFilesThread lists. The input is matched against the
//!   paths, ignoring case; under three characters only the open files are
//!   searched. The first row whose name starts with the input is selected,
//!   else the first row. An input naming an existing file that matches
//!   nothing is added as a row.
//! - Go to Line (QuickOpenLines, Ctrl+L, symbol ':'): one hint row; Enter
//!   goes to the line if it is valid.
//! - Quick Open Symbol (QuickOpenMimeType with GolangSymbol, Ctrl+Shift+O,
//!   symbol '@'): the open file's outline as a tree, all expanded, from the
//!   language server's document symbols. A row is shown if its name
//!   contains the input, ignoring case, and its parent is shown. The first
//!   top-level row whose name starts with the input is selected and the
//!   editor goes there; else the first row is selected. Moving through the
//!   rows takes the editor along; Enter on a row with children folds or
//!   unfolds it, on another goes there and closes.
//!
//! As in QuickOpenManager::filterChanged, an input starting with ':' or '@'
//! uses the line or symbol filter and any other input the file filter. Up
//! and Down move through the rows, wrapping; Enter opens or goes; Escape
//! closes.
//!
//! Deviations: the filter applies as the input changes (LiteIDE waits
//! 300 ms, and Enter can act on the previous filter meanwhile); a file row
//! added for an existing path is selected (LiteIDE adds it unselected); the
//! "~", ">" and "?" filters are not there, and the empty input shows a
//! hint about the available filters instead of LiteIDE's "Type '?' ...".

const std = @import("std");
const vaxis = @import("vaxis");
const LineEdit = @import("LineEdit.zig");
const Clipboard = @import("Clipboard.zig");
const FileFinder = @import("FileFinder.zig");
const search = @import("search.zig");
const LspClient = @import("LspClient.zig");
const text_layout = @import("text_layout.zig");
const Theme = @import("theme.zig").Theme;
const mouse = @import("mouse.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const QuickOpen = @This();

const line_symbol = ":";
const symbol_symbol = "@";
/// Rows of the list in the file filter; LiteIDE's popup is at least 300
/// pixels high.
const list_rows = 10;

allocator: Allocator,
io: std.Io,
visible: bool = false,
input: LineEdit,
filter: Filter = .files,

/// Set by `show`: what the filters need about the editors.
line_count: usize = 1,
open_paths: std.ArrayList([]u8) = .empty,
folders: std.ArrayList([]u8) = .empty,

/// The line filter's single row.
item: std.ArrayList(u8) = .empty,

/// The file filter's rows: the open files first (`open_count` of them),
/// then the listed ones (QuickOpenFiles::m_filesModel).
items: std.ArrayList(Item) = .empty,
open_count: usize = 0,
/// Whether the file filter was set up since the popup opened
/// (QuickOpenManager::m_updateMap).
files_ready: bool = false,
finder: FileFinder,
/// Indices into `items` of the rows shown.
rows: std.ArrayList(usize) = .empty,
/// Index into `rows`; null when nothing is selected.
selected: ?usize = null,
scroll: usize = 0,
found: std.ArrayList([]u8) = .empty,
/// The outline, depth first; owned.
symbols: std.ArrayList(Symbol) = .empty,
symbols_state: SymbolsState = .none,
/// Indexes into `symbols` of the rows shown.
symbol_rows: std.ArrayList(usize) = .empty,
/// An index into `symbols`.
selected_symbol: ?usize = null,
width_method: text_layout.WidthMethod = .wcwidth,
/// False after the wheel scrolled the selection out of view.
follow_selection: bool = true,
/// Where the popup and its list were drawn last, and the row or field the
/// left button went down on.
box_rect: mouse.Rect = .{},
list_rect: mouse.Rect = .{},
pressed: ?Pressed = null,

const Pressed = union(enum) { input, row: usize };

pub const Filter = enum { files, lines, symbols };

pub const SymbolsState = enum {
    none,
    /// The owner should ask the language server (`symbolsRequested`).
    wanted,
    loading,
    ready,
    /// The file has no language server.
    unavailable,
};

pub const Symbol = struct {
    name: []u8,
    detail: []u8,
    depth: usize,
    /// Where the name is; the character in the server's encoding.
    position: LspClient.Position,
    /// The index past its last descendant.
    end: usize,
    expanded: bool = true,
};

pub const Item = struct {
    /// '*' for an open file, 'f' for a listed one.
    marker: u8,
    /// Owned.
    path: []u8,

    pub fn name(item: Item) []const u8 {
        return std.fs.path.basename(item.path);
    }
};

pub const Action = union(enum) {
    none,
    close,
    /// A 1-based line number.
    go_to_line: usize,
    /// Owned by the popup.
    open_file: []const u8,
    /// The editor goes to the symbol; the popup stays.
    preview_symbol: LspClient.Position,
    /// The editor goes to the symbol; the popup closes.
    go_to_symbol: LspClient.Position,
};

/// What the popup needs to know about the editors when it opens.
pub const Context = struct {
    line_count: usize,
    /// Paths of the open files.
    open_paths: []const []const u8,
    /// FindFilesThread's folders: the open file's folder, then the tree's.
    folders: []const []const u8,
};

pub fn init(allocator: Allocator, io: std.Io) QuickOpen {
    return .{ .allocator = allocator, .io = io, .input = .init(allocator), .finder = .init(allocator, io) };
}

pub fn deinit(self: *QuickOpen) void {
    self.finder.deinit();
    self.input.deinit();
    self.item.deinit(self.allocator);
    freePaths(self.allocator, &self.open_paths);
    freePaths(self.allocator, &self.folders);
    freePaths(self.allocator, &self.found);
    self.clearItems();
    self.items.deinit(self.allocator);
    self.rows.deinit(self.allocator);
    self.clearSymbols();
    self.symbols.deinit(self.allocator);
    self.symbol_rows.deinit(self.allocator);
    self.* = undefined;
}

fn freePaths(allocator: Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |path| allocator.free(path);
    list.deinit(allocator);
}

fn clearItems(self: *QuickOpen) void {
    for (self.items.items) |item| self.allocator.free(item.path);
    self.items.clearRetainingCapacity();
    self.open_count = 0;
    self.rows.clearRetainingCapacity();
    self.selected = null;
    self.scroll = 0;
}

pub fn setClipboard(self: *QuickOpen, clipboard: *Clipboard) void {
    self.input.clipboard = clipboard;
}

fn copyPaths(self: *QuickOpen, list: *std.ArrayList([]u8), paths: []const []const u8) !void {
    for (list.items) |path| self.allocator.free(path);
    list.clearRetainingCapacity();
    for (paths) |path| {
        const copy = try self.allocator.dupe(u8, path);
        list.append(self.allocator, copy) catch |err| {
            self.allocator.free(copy);
            return err;
        };
    }
}

/// QuickOpenManager::showBySymbol: Ctrl+P with "" (files), Ctrl+L with
/// ":", Ctrl+Shift+O with "@".
pub fn show(self: *QuickOpen, filter: Filter, context: Context) !void {
    self.hide();
    self.line_count = context.line_count;
    try self.copyPaths(&self.open_paths, context.open_paths);
    try self.copyPaths(&self.folders, context.folders);
    self.visible = true;
    self.filter = filter;
    _ = try self.input.setText(switch (filter) {
        .files => "",
        .lines => line_symbol,
        .symbols => symbol_symbol,
    });
    _ = try self.update();
}

/// QuickOpenManager::hideWidget.
pub fn hide(self: *QuickOpen) void {
    self.visible = false;
    self.finder.stop();
    self.files_ready = false;
    self.clearItems();
    self.clearSymbols();
}

fn clearSymbols(self: *QuickOpen) void {
    for (self.symbols.items) |symbol| {
        self.allocator.free(symbol.name);
        self.allocator.free(symbol.detail);
    }
    self.symbols.clearRetainingCapacity();
    self.symbol_rows.clearRetainingCapacity();
    self.selected_symbol = null;
    self.symbols_state = .none;
    self.scroll = 0;
}

/// True once if the owner should ask the language server for the outline;
/// it answers with `setSymbols` or `symbolsUnavailable`.
pub fn symbolsRequested(self: *QuickOpen) bool {
    if (self.symbols_state != .wanted) return false;
    self.symbols_state = .loading;
    return true;
}

pub fn symbolsUnavailable(self: *QuickOpen) void {
    if (self.symbols_state == .loading) self.symbols_state = .unavailable;
}

pub fn paste(self: *QuickOpen, text: []const u8) !Action {
    if (try self.input.insert(text) == .changed) return self.update();
    return .none;
}

/// QuickOpenManager::filterChanged.
fn update(self: *QuickOpen) !Action {
    const text = self.input.value();
    const previous = self.filter;
    self.filter = if (std.mem.startsWith(u8, text, line_symbol))
        .lines
    else if (std.mem.startsWith(u8, text, symbol_symbol)) .symbols else .files;
    switch (self.filter) {
        .lines => try self.updateLines(text[line_symbol.len..]),
        .symbols => {
            // QuickOpenManager::setCurrentFilter and updateModel: the
            // outline is read again each time the filter is chosen.
            if (previous != .symbols or self.symbols_state == .none) {
                self.clearSymbols();
                self.symbols_state = .wanted;
            }
            return self.filterSymbols(text[symbol_symbol.len..]);
        },
        .files => {
            if (!self.files_ready) try self.setUpFiles();
            try self.filterFiles(text);
        },
    }
    if (previous == .symbols) self.clearSymbols();
    return .none;
}

// ---------------------------------------------------------------------------
// Go to Line
// ---------------------------------------------------------------------------

/// QString::toInt: optional surrounding whitespace and sign, decimal digits.
fn parseLine(text: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, text, " \t\n\r\x0b\x0c");
    if (trimmed.len == 0) return null;
    const value = std.fmt.parseInt(i32, trimmed, 10) catch return null;
    return value;
}

/// The line the input names, if it is in range.
fn validLine(self: QuickOpen) ?usize {
    const text = self.input.value();
    if (!std.mem.startsWith(u8, text, line_symbol)) return null;
    const line = parseLine(text[line_symbol.len..]) orelse return null;
    if (line <= 0 or line > self.line_count) return null;
    return @intCast(line);
}

/// QuickOpenLines::update.
fn updateLines(self: *QuickOpen, _: []const u8) !void {
    self.item.clearRetainingCapacity();
    if (self.validLine()) |line| {
        try self.item.print(self.allocator, "Go to Line {d}", .{line});
    } else {
        try self.item.print(self.allocator, "Type a line number between 1 and {d} to navigate to", .{self.line_count});
    }
}

// ---------------------------------------------------------------------------
// Quick Open Symbol
// ---------------------------------------------------------------------------

/// Reads a textDocument/documentSymbol answer: DocumentSymbol trees, or
/// flat SymbolInformation. The rows are filtered by the input as it is.
pub fn setSymbols(self: *QuickOpen, result: std.json.Value) !void {
    if (self.filter != .symbols or self.symbols_state != .loading) return;
    self.clearSymbols();
    self.symbols_state = .ready;
    if (result == .array) try self.appendSymbols(result.array.items, 0);
    // GolangSymbol::finished fills the model and expands it; the filter
    // and the selection are not run again.
    try self.updateSymbolRows();
}

fn appendSymbols(self: *QuickOpen, values: []const std.json.Value, depth: usize) !void {
    for (values) |value| {
        if (value != .object) continue;
        const object = value.object;
        const name = object.get("name") orelse continue;
        if (name != .string) continue;
        const position = if (object.get("selectionRange")) |range|
            LspClient.rangeStart(range)
        else if (object.get("location")) |location|
            (if (location == .object) LspClient.rangeStart(location.object.get("range")) else null)
        else
            null;
        const at = position orelse continue;
        const detail: []const u8 = if (object.get("detail")) |d| (if (d == .string) d.string else "") else "";
        const index = self.symbols.items.len;
        try self.symbols.ensureUnusedCapacity(self.allocator, 1);
        const name_copy = try self.allocator.dupe(u8, name.string);
        errdefer self.allocator.free(name_copy);
        const detail_copy = try self.allocator.dupe(u8, detail);
        self.symbols.appendAssumeCapacity(.{
            .name = name_copy,
            .detail = detail_copy,
            .depth = depth,
            .position = at,
            .end = index + 1,
        });
        if (object.get("children")) |children| if (children == .array) {
            try self.appendSymbols(children.array.items, depth + 1);
        };
        self.symbols.items[index].end = self.symbols.items.len;
    }
}

/// QSortFilterProxyModel with a fixed string, ignoring case: a row is
/// accepted if its name contains the input and its parent is accepted.
fn symbolAccepted(self: QuickOpen, index: usize) bool {
    const text = self.input.value();
    const filter = if (std.mem.startsWith(u8, text, symbol_symbol)) text[symbol_symbol.len..] else text;
    return search.containsFolded(self.symbols.items[index].name, filter);
}

/// Whether the tree view shows children under the row.
fn hasShownChildren(self: QuickOpen, index: usize) bool {
    const symbol = self.symbols.items[index];
    var child = index + 1;
    while (child < symbol.end) : (child = self.symbols.items[child].end) {
        if (self.symbolAccepted(child)) return true;
    }
    return false;
}

/// The rows the tree view shows: accepted rows under expanded, accepted
/// parents.
fn updateSymbolRows(self: *QuickOpen) !void {
    self.symbol_rows.clearRetainingCapacity();
    var index: usize = 0;
    while (index < self.symbols.items.len) {
        const symbol = self.symbols.items[index];
        if (!self.symbolAccepted(index)) {
            index = symbol.end;
            continue;
        }
        try self.symbol_rows.append(self.allocator, index);
        index = if (symbol.expanded) index + 1 else symbol.end;
    }
    if (self.selected_symbol) |selected| {
        if (std.mem.indexOfScalar(usize, self.symbol_rows.items, selected) == null) self.selected_symbol = null;
    }
}

/// GolangSymbol::filterChanged.
fn filterSymbols(self: *QuickOpen, text: []const u8) !Action {
    try self.updateSymbolRows();
    self.selected_symbol = null;
    self.scroll = 0;
    for (self.symbol_rows.items) |index| {
        const symbol = self.symbols.items[index];
        if (symbol.depth == 0 and search.startsWithFolded(symbol.name, text)) {
            self.selected_symbol = index;
            return .{ .preview_symbol = symbol.position };
        }
    }
    if (self.symbol_rows.items.len > 0) self.selected_symbol = self.symbol_rows.items[0];
    return .none;
}

// ---------------------------------------------------------------------------
// Go to File
// ---------------------------------------------------------------------------

fn openLessThan(_: void, a: Item, b: Item) bool {
    // QuickOpenFiles sorts "name;path" strings.
    const a_name = a.name();
    const b_name = b.name();
    const n = @min(a_name.len, b_name.len);
    switch (std.mem.order(u8, a_name[0..n], b_name[0..n])) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a_name.len != b_name.len) {
        // The shorter name is followed by ';', compared with the longer
        // name's next byte.
        return if (a_name.len < b_name.len) ';' < b_name[n] else a_name[n] < ';';
    }
    return std.mem.lessThan(u8, a.path, b.path);
}

/// QuickOpenFiles::updateModel and startFindThread.
fn setUpFiles(self: *QuickOpen) !void {
    self.files_ready = true;
    self.clearItems();
    for (self.open_paths.items) |path| {
        const copy = try self.allocator.dupe(u8, path);
        self.items.append(self.allocator, .{ .marker = '*', .path = copy }) catch |err| {
            self.allocator.free(copy);
            return err;
        };
    }
    std.mem.sort(Item, self.items.items, {}, openLessThan);
    self.open_count = self.items.items.len;
    const paths: []const []const u8 = @ptrCast(self.open_paths.items);
    const folders: []const []const u8 = @ptrCast(self.folders.items);
    try self.finder.start(folders, paths, FileFinder.default_max);
}

/// QString::size: UTF-16 code units.
fn utf16Length(text: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        count += if (len == 4) 2 else 1;
        i += @min(len, text.len - i);
    }
    return count;
}

/// The rows the input searches: all of them from three characters on.
fn sourceCount(self: QuickOpen, text: []const u8) usize {
    return if (utf16Length(text) >= 3) self.items.items.len else self.open_count;
}

/// QuickOpenFiles::filterChanged.
fn filterFiles(self: *QuickOpen, text: []const u8) !void {
    self.rows.clearRetainingCapacity();
    self.selected = null;
    self.scroll = 0;
    const count = self.sourceCount(text);
    for (self.items.items[0..count], 0..) |item, i| {
        if (search.containsFolded(item.path, text)) try self.rows.append(self.allocator, i);
    }
    for (self.rows.items, 0..) |index, row| {
        if (search.startsWithFolded(self.items.items[index].name(), text)) {
            self.selected = row;
            return;
        }
    }
    if (self.rows.items.len > 0) {
        self.selected = 0;
        return;
    }
    if (text.len == 0) return;
    const stat = std.Io.Dir.cwd().statFile(self.io, text, .{}) catch return;
    if (stat.kind != .file) return;
    const copy = try self.allocator.dupe(u8, text);
    self.items.append(self.allocator, .{ .marker = 'f', .path = copy }) catch |err| {
        self.allocator.free(copy);
        return err;
    };
    if (self.sourceCount(text) == self.items.items.len) {
        try self.rows.append(self.allocator, self.items.items.len - 1);
        self.selected = 0;
    }
}

/// Takes the files listed since the last call (QuickOpenFiles::findResult).
/// New rows that match the input are added; the selection stays.
pub fn poll(self: *QuickOpen) !void {
    if (!self.finder.running) return;
    defer self.found.clearRetainingCapacity();
    _ = self.finder.poll(&self.found) catch |err| {
        for (self.found.items) |path| self.allocator.free(path);
        return err;
    };
    try self.items.ensureUnusedCapacity(self.allocator, self.found.items.len);
    const text = self.input.value();
    for (self.found.items, 0..) |path, n| {
        self.items.appendAssumeCapacity(.{ .marker = 'f', .path = path });
        if (self.filter != .files or self.sourceCount(text) != self.items.items.len) continue;
        if (!search.containsFolded(path, text)) continue;
        self.rows.append(self.allocator, self.items.items.len - 1) catch |err| {
            // The rest are not in `items` yet.
            for (self.found.items[n + 1 ..]) |rest| self.allocator.free(rest);
            return err;
        };
    }
}

pub fn containsMouse(self: QuickOpen, e: mouse.Event) bool {
    return e.in(self.box_rect);
}

/// The popup (Qt::Popup) closes on a press outside it. In the list a
/// press selects a row and a click (the release on the same row) acts as
/// Enter does on it: QuickOpenWidget's clicked and activated both reach
/// QuickOpenManager::selected. A click on a symbol's arrow opens or
/// closes it.
pub fn handleMouse(self: *QuickOpen, e: mouse.Event) !Action {
    if (e.isWheel()) {
        if (!e.in(self.list_rect)) return .none;
        const count = switch (self.filter) {
            .lines => 0,
            .files => self.rows.items.len,
            .symbols => self.symbol_rows.items.len,
        };
        const target = @as(isize, @intCast(self.scroll)) + e.wheelLines();
        self.scroll = @min(count -| self.list_rect.height, @as(usize, @intCast(@max(0, target))));
        self.follow_selection = false;
        return .none;
    }
    switch (e.kind) {
        .press => {
            self.pressed = null;
            if (!self.containsMouse(e)) return .close;
            if (e.button != .left) return .none;
            if (self.input.mousePress(e)) {
                self.pressed = .input;
                return .none;
            }
            const row = self.rowAt(e) orelse return .none;
            self.pressed = .{ .row = row };
            return self.selectRow(row, e);
        },
        .drag => if (self.pressed) |pressed| switch (pressed) {
            .input => self.input.mouseDrag(e),
            .row => if (self.rowAt(e)) |row| {
                self.pressed = .{ .row = row };
                return self.selectRow(row, null);
            },
        },
        .release => {
            const pressed = self.pressed orelse return .none;
            self.pressed = null;
            switch (pressed) {
                .input => {},
                .row => |row| if (self.rowAt(e) == row) return self.handleKey(.{ .codepoint = Key.enter }),
            }
        },
        .motion => {},
    }
    return .none;
}

/// The list row under the event.
fn rowAt(self: QuickOpen, e: mouse.Event) ?usize {
    if (!e.in(self.list_rect)) return null;
    const y: usize = @intCast(e.y(self.list_rect));
    const row = switch (self.filter) {
        .lines => y,
        .files, .symbols => self.scroll + y,
    };
    const count = switch (self.filter) {
        .lines => @as(usize, if (self.validLine() != null) 1 else 0),
        .files => self.rows.items.len,
        .symbols => self.symbol_rows.items.len,
    };
    return if (row < count) row else null;
}

/// Makes `row` the current row; `press` is the press on it, if any, which
/// opens or closes a symbol when on its arrow.
fn selectRow(self: *QuickOpen, row: usize, press: ?mouse.Event) !Action {
    self.follow_selection = true;
    switch (self.filter) {
        .lines => {},
        .files => self.selected = row,
        .symbols => {
            const index = self.symbol_rows.items[row];
            const symbol = &self.symbols.items[index];
            if (press) |e| if (self.hasShownChildren(index) and e.x(self.list_rect) == symbol.depth * 2) {
                symbol.expanded = !symbol.expanded;
                self.pressed = null;
                try self.updateSymbolRows();
            };
            if (self.selected_symbol != index) {
                self.selected_symbol = index;
                return .{ .preview_symbol = symbol.position };
            }
        },
    }
    return .none;
}

pub fn handleKey(self: *QuickOpen, key: Key) !Action {
    self.follow_selection = true;
    if (key.matches(Key.escape, .{})) return .close;
    if (key.codepoint == Key.enter or key.codepoint == Key.kp_enter) {
        switch (self.filter) {
            .lines => return .{ .go_to_line = self.validLine() orelse return .none },
            .files => {
                const row = self.selected orelse return .none;
                return .{ .open_file = self.items.items[self.rows.items[row]].path };
            },
            // QuickOpenManager::selected.
            .symbols => {
                const index = self.selected_symbol orelse return .none;
                if (self.hasShownChildren(index)) {
                    self.symbols.items[index].expanded = !self.symbols.items[index].expanded;
                    try self.updateSymbolRows();
                    return .none;
                }
                return .{ .go_to_symbol = self.symbols.items[index].position };
            },
        }
    }
    if (self.filter == .symbols and self.symbol_rows.items.len > 0) {
        const rows = self.symbol_rows.items;
        const current = if (self.selected_symbol) |index| std.mem.indexOfScalar(usize, rows, index) else null;
        // QuickOpenWidget::eventFilter: indexAbove and indexBelow, else the
        // last or first row; the editor follows (indexChanage).
        if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{})) {
            const row = if (current) |row| (if (row == 0) rows.len - 1 else row - 1) else rows.len - 1;
            self.selected_symbol = rows[row];
            return .{ .preview_symbol = self.symbols.items[rows[row]].position };
        }
        if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{})) {
            const row = if (current) |row| (if (row + 1 == rows.len) 0 else row + 1) else 0;
            self.selected_symbol = rows[row];
            return .{ .preview_symbol = self.symbols.items[rows[row]].position };
        }
    }
    // QuickOpenWidget::eventFilter.
    if (self.filter == .files and self.rows.items.len > 0) {
        const last = self.rows.items.len - 1;
        if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{})) {
            self.selected = if (self.selected) |row| (if (row == 0) last else row - 1) else last;
            return .none;
        }
        if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{})) {
            self.selected = if (self.selected) |row| (if (row == last) 0 else row + 1) else 0;
            return .none;
        }
    }
    if (try self.input.handleKey(key) == .changed) return self.update();
    return .none;
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

/// The end of `text` that fits in `width` columns, with "…" in front when
/// cut (Qt::ElideLeft).
fn elideLeft(self: QuickOpen, arena: Allocator, text: []const u8, width: usize) ![]const u8 {
    if (text_layout.columnOf(text, text.len, self.width_method) <= width) return text;
    if (width == 0) return "";
    var start: usize = 0;
    const total = text_layout.columnOf(text, text.len, self.width_method);
    while (start < text.len and total - text_layout.columnOf(text, start, self.width_method) > width - 1) {
        start = text_layout.nextBoundary(text, start);
    }
    return std.fmt.allocPrint(arena, "…{s}", .{text[start..]});
}

/// Draws the popup at the top of `area`, centered.
pub fn draw(self: *QuickOpen, area: vaxis.Window, theme: Theme, arena: Allocator) !void {
    const wanted: u16 = if (self.filter == .lines) 72 else 100;
    const width: u16 = @min(area.width, @max(@as(u16, 40), @min(area.width -| 4, wanted)));
    const inner_rows: u16 = if (self.filter == .lines) 2 else 1 + list_rows;
    const height: u16 = @min(area.height, inner_rows + 2);
    if (width < 8 or height < 4) return;
    const box = area.child(.{
        .x_off = @intCast((area.width - width) / 2),
        .y_off = 0,
        .width = width,
        .height = height,
        .border = .{ .where = .all, .style = theme.border_focused },
    });
    box.clear();
    self.box_rect = .{ .x = box.x_off - 1, .y = box.y_off - 1, .width = width, .height = height };
    self.input.draw(box.child(.{ .height = 1 }), theme, true);
    const list = box.child(.{ .y_off = 1, .height = box.height -| 1 });
    self.list_rect = .of(list);
    switch (self.filter) {
        .lines => {
            const row = list.child(.{ .height = 1 });
            row.fill(.{ .style = theme.selected });
            _ = row.printSegment(.{ .text = self.item.items, .style = theme.selected }, .{ .wrap = .none });
        },
        .files => try self.drawFiles(list, theme, arena),
        .symbols => try self.drawSymbols(list, theme, arena),
    }
}

fn drawSymbols(self: *QuickOpen, list: vaxis.Window, theme: Theme, arena: Allocator) !void {
    const hint: ?[]const u8 = switch (self.symbols_state) {
        .none, .wanted, .loading => "Reading the outline...",
        // QuickOpenMimeType's message.
        .unavailable => "not found symbol",
        .ready => null,
    };
    if (hint) |text| {
        _ = list.printSegment(.{ .text = text, .style = theme.line_number }, .{ .wrap = .none });
        return;
    }
    const height: usize = list.height;
    if (height == 0) return;
    const rows = self.symbol_rows.items;
    if (self.selected_symbol) |selected| if (self.follow_selection) if (std.mem.indexOfScalar(usize, rows, selected)) |row| {
        if (row < self.scroll) self.scroll = row;
        if (row >= self.scroll + height) self.scroll = row - height + 1;
    };
    self.scroll = @min(self.scroll, rows.len -| height);
    const end = @min(rows.len, self.scroll + height);
    for (rows[self.scroll..end], 0..) |index, y| {
        const symbol = self.symbols.items[index];
        const row = list.child(.{ .y_off = @intCast(y), .height = 1 });
        const is_selected = self.selected_symbol == index;
        const style = if (is_selected) theme.selected else vaxis.Style{};
        if (is_selected) row.fill(.{ .style = style });
        // QTreeView's branch arrows.
        const branch: []const u8 = if (!self.hasShownChildren(index)) " " else if (symbol.expanded) "▾" else "▸";
        const indent: u16 = @intCast(@min(symbol.depth * 2, row.width));
        var column = row.printSegment(.{ .text = branch, .style = style }, .{ .col_offset = indent, .wrap = .none }).col;
        const name = try text_layout.sanitize(arena, symbol.name);
        column = row.printSegment(.{ .text = name, .style = style }, .{ .col_offset = column + 1, .wrap = .none }).col;
        if (symbol.detail.len == 0 or column + 2 >= row.width) continue;
        const detail = try text_layout.sanitize(arena, symbol.detail);
        const detail_style = if (is_selected) style else theme.line_number;
        _ = row.printSegment(.{ .text = detail, .style = detail_style }, .{ .col_offset = column + 2, .wrap = .none });
    }
}

fn drawFiles(self: *QuickOpen, list: vaxis.Window, theme: Theme, arena: Allocator) !void {
    if (self.input.value().len == 0 and self.rows.items.len == 0) {
        _ = list.printSegment(.{ .text = "Type part of a file's path, or ':' and a line number", .style = theme.line_number }, .{ .wrap = .none });
        return;
    }
    const height: usize = list.height;
    if (height == 0) return;
    if (self.selected) |row| if (self.follow_selection) {
        if (row < self.scroll) self.scroll = row;
        if (row >= self.scroll + height) self.scroll = row - height + 1;
    };
    self.scroll = @min(self.scroll, self.rows.items.len -| height);
    const end = @min(self.rows.items.len, self.scroll + height);

    // Columns sized to their contents, as LiteIDE's view resizes them.
    var name_width: usize = 0;
    for (self.rows.items[self.scroll..end]) |index| {
        const name = try text_layout.sanitize(arena, self.items.items[index].name());
        name_width = @max(name_width, text_layout.columnOf(name, name.len, self.width_method));
    }
    name_width = @min(name_width, list.width / 2);

    for (self.rows.items[self.scroll..end], 0..) |index, y| {
        const item = self.items.items[index];
        const row = list.child(.{ .y_off = @intCast(y), .height = 1 });
        const style = if (self.selected == self.scroll + y) theme.selected else vaxis.Style{};
        if (self.selected == self.scroll + y) row.fill(.{ .style = style });
        const marker: []const u8 = if (item.marker == '*') "*" else "f";
        _ = row.printSegment(.{ .text = marker, .style = style }, .{ .wrap = .none });
        const name = try self.elideLeft(arena, try text_layout.sanitize(arena, item.name()), name_width);
        _ = row.printSegment(.{ .text = name, .style = style }, .{ .col_offset = 2, .wrap = .none });
        const path_col: usize = 2 + name_width + 2;
        if (path_col >= row.width) continue;
        const path = try self.elideLeft(arena, try text_layout.sanitize(arena, item.path), row.width - path_col);
        var path_style = theme.line_number;
        if (self.selected == self.scroll + y) path_style = style;
        _ = row.printSegment(.{ .text = path, .style = path_style }, .{ .col_offset = @intCast(path_col), .wrap = .none });
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn typeText(q: *QuickOpen, text: []const u8) !void {
    for (text) |*c| _ = try q.handleKey(.{ .codepoint = c.*, .text = c[0..1] });
}

fn waitForFiles(q: *QuickOpen) !void {
    while (q.finder.running) {
        try q.poll();
        try q.io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "go to line follows QuickOpenLines" {
    var q: QuickOpen = .init(testing.allocator, testing.io);
    defer q.deinit();
    try q.show(.lines, .{ .line_count = 120, .open_paths = &.{}, .folders = &.{} });
    try testing.expectEqualStrings(":", q.input.value());
    try testing.expectEqualStrings("Type a line number between 1 and 120 to navigate to", q.item.items);
    try testing.expectEqual(Action.none, try q.handleKey(.{ .codepoint = Key.enter }));

    try typeText(&q, " 42 ");
    try testing.expectEqualStrings("Go to Line 42", q.item.items);
    try testing.expectEqual(Action{ .go_to_line = 42 }, try q.handleKey(.{ .codepoint = Key.enter }));

    try typeText(&q, "0");
    try testing.expectEqualStrings("Type a line number between 1 and 120 to navigate to", q.item.items);
    try testing.expectEqual(Action.none, try q.handleKey(.{ .codepoint = Key.enter }));
    try testing.expectEqual(Action.close, try q.handleKey(.{ .codepoint = Key.escape }));
}

fn rowNames(q: *QuickOpen, out: *std.ArrayList(u8)) ![]const u8 {
    out.clearRetainingCapacity();
    for (q.rows.items, 0..) |index, row| {
        const item = q.items.items[index];
        if (q.selected == row) try out.append(testing.allocator, '>');
        try out.append(testing.allocator, item.marker);
        try out.appendSlice(testing.allocator, item.name());
        try out.append(testing.allocator, ' ');
    }
    return out.items;
}

test "go to file follows QuickOpenFiles" {
    // The input is matched against whole paths, so the random folder name
    // must not contain it.
    var tmp = testing.tmpDir(.{});
    while (search.containsFolded(&tmp.sub_path, "ap")) {
        tmp.cleanup();
        tmp = testing.tmpDir(.{});
    }
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/App.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/app_test.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "" });
    const root = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root);
    const open_main = try std.fmt.allocPrint(testing.allocator, "{s}/src/main.zig", .{root});
    defer testing.allocator.free(open_main);
    const notes = try std.fmt.allocPrint(testing.allocator, "{s}/notes.txt", .{root});
    defer testing.allocator.free(notes);

    var q: QuickOpen = .init(testing.allocator, io);
    defer q.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    try q.show(.files, .{ .line_count = 1, .open_paths = &.{open_main}, .folders = &.{root} });
    try waitForFiles(&q);
    // Under three characters only the open files.
    try testing.expectEqualStrings(">*main.zig ", try rowNames(&q, &out));
    try typeText(&q, "ap");
    try testing.expectEqualStrings("", try rowNames(&q, &out));
    // Matched against the path, ignoring case; the first name starting with
    // the input is selected.
    try typeText(&q, "p");
    try testing.expectEqualStrings(">fApp.zig fapp_test.zig ", try rowNames(&q, &out));
    _ = try q.handleKey(.{ .codepoint = Key.up });
    try testing.expectEqualStrings("fApp.zig >fapp_test.zig ", try rowNames(&q, &out));
    _ = try q.handleKey(.{ .codepoint = Key.down });
    try testing.expectEqualStrings(">fApp.zig fapp_test.zig ", try rowNames(&q, &out));
    const action = try q.handleKey(.{ .codepoint = Key.enter });
    try testing.expect(std.mem.endsWith(u8, action.open_file, "src/App.zig"));

    // "src" matches every path under src; none starts with it, so the
    // first row is selected.
    _ = try q.input.setText("src");
    _ = try q.update();
    try testing.expectEqualStrings(">*main.zig fApp.zig fapp_test.zig ", try rowNames(&q, &out));

    // A path to an existing file that matches nothing is added.
    _ = try q.input.setText(notes);
    _ = try q.update();
    try testing.expectEqualStrings(">fnotes.txt ", try rowNames(&q, &out));

    // ':' switches to the line filter and back.
    _ = try q.input.setText(":");
    _ = try q.update();
    try testing.expectEqual(Filter.lines, q.filter);
    _ = try q.handleKey(.{ .codepoint = Key.backspace });
    try testing.expectEqual(Filter.files, q.filter);
    try testing.expectEqualStrings(">*main.zig ", try rowNames(&q, &out));
}

fn symbolNames(q: *QuickOpen, out: *std.ArrayList(u8)) ![]const u8 {
    out.clearRetainingCapacity();
    for (q.symbol_rows.items) |index| {
        const symbol = q.symbols.items[index];
        if (q.selected_symbol == index) try out.append(testing.allocator, '>');
        for (0..symbol.depth) |_| try out.append(testing.allocator, '.');
        try out.appendSlice(testing.allocator, symbol.name);
        try out.append(testing.allocator, ' ');
    }
    return out.items;
}

test "quick open symbol follows GolangSymbol" {
    var q: QuickOpen = .init(testing.allocator, testing.io);
    defer q.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    try q.show(.symbols, .{ .line_count = 1, .open_paths = &.{}, .folders = &.{} });
    try testing.expectEqualStrings("@", q.input.value());
    try testing.expect(q.symbolsRequested());
    try testing.expect(!q.symbolsRequested());

    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\[{"name":"Point","kind":23,"range":{"start":{"line":0,"character":0},"end":{"line":3,"character":2}},
        \\  "selectionRange":{"start":{"line":0,"character":6},"end":{"line":0,"character":11}},
        \\  "children":[
        \\    {"name":"x","kind":8,"selectionRange":{"start":{"line":1,"character":4},"end":{"line":1,"character":5}}},
        \\    {"name":"init","detail":"fn () Point","kind":12,"selectionRange":{"start":{"line":2,"character":8},"end":{"line":2,"character":12}}}]},
        \\ {"name":"main","kind":12,"selectionRange":{"start":{"line":5,"character":7},"end":{"line":5,"character":11}}},
        \\ {"name":"pointless","kind":13,"location":{"uri":"file:///a.zig","range":{"start":{"line":7,"character":0},"end":{"line":7,"character":9}}}}]
    , .{});
    defer parsed.deinit();
    try q.setSymbols(parsed.value);
    // All expanded, nothing selected until the input changes.
    try testing.expectEqualStrings("Point .x .init main pointless ", try symbolNames(&q, &out));
    try testing.expectEqual(Action{ .preview_symbol = .{ .line = 0, .character = 6 } }, try q.handleKey(.{ .codepoint = Key.down }));

    // A row needs its parent shown; the first top-level row starting with
    // the input is selected and gone to.
    try testing.expectEqual(Action{ .preview_symbol = .{ .line = 0, .character = 6 } }, try q.handleKey(.{ .codepoint = 'p', .text = "p" }));
    try testing.expectEqualStrings(">Point pointless ", try symbolNames(&q, &out));
    try testing.expectEqual(Action{ .preview_symbol = .{ .line = 0, .character = 6 } }, try q.handleKey(.{ .codepoint = Key.backspace }));
    try testing.expectEqual(Action.none, try q.handleKey(.{ .codepoint = 'i', .text = "i" }));
    try testing.expectEqual(Action.none, try q.handleKey(.{ .codepoint = 'n', .text = "n" }));
    // No top-level row starts with "in": the first row is selected without
    // going there.
    try testing.expectEqualStrings(">Point .init main pointless ", try symbolNames(&q, &out));

    // Enter folds a row with children shown; on a leaf it goes there.
    try testing.expectEqual(Action.none, try q.handleKey(.{ .codepoint = Key.enter }));
    try testing.expectEqualStrings(">Point main pointless ", try symbolNames(&q, &out));
    try testing.expectEqual(Action{ .preview_symbol = .{ .line = 7, .character = 0 } }, try q.handleKey(.{ .codepoint = Key.up }));
    try testing.expectEqual(Action{ .go_to_symbol = .{ .line = 7, .character = 0 } }, try q.handleKey(.{ .codepoint = Key.enter }));

    // Without the '@' the file filter is back.
    _ = try q.input.setText("x");
    _ = try q.update();
    try testing.expectEqual(Filter.files, q.filter);
    try testing.expectEqual(0, q.symbols.items.len);
}
