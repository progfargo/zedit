//! LiteIDE's "Search Result" tool window for File Search: a form (search
//! text, options, directory, filter) and the results, grouped by file and
//! expanded as they arrive (Qt Creator's SearchResultWidget, which LiteIDE
//! uses).
//!
//! Form defaults follow LiteIDE: whole word, match case and regular
//! expression off, scan subdirectories and auto switch on, the directory
//! starting at the home folder. The text and directory fields keep a
//! history (editable QComboBoxes: Up/Down pick an entry). LiteIDE's filter
//! list starts with "*.go"; zedit puts "*.zig;*.zon" first.

const std = @import("std");
const vaxis = @import("vaxis");
const LineEdit = @import("LineEdit.zig");
const Clipboard = @import("Clipboard.zig");
const FileSearch = @import("FileSearch.zig");
const text_layout = @import("text_layout.zig");
const Theme = @import("theme.zig").Theme;
const mouse = @import("mouse.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const SearchPanel = @This();

pub const default_filters = [_][]const u8{
    "*.zig;*.zon",
    "*.go",
    "*.lua;*.wlua",
    "*.c;*.cpp;*.cxx;*.cc;*.c++;*.h;*.hpp;*.hh;*.hxx;*.h++;*.hcc;*.moc",
    "*.htm;*.html;*.shtml;*.shtm",
    "*",
};

allocator: Allocator,
mode: Mode = .form,

text_field: LineEdit,
dir_field: LineEdit,
filter_field: LineEdit,
field: Field = .text,
text_history: History = .{},
dir_history: History = .{},
filter_history: History = .{},

match_word: bool = false,
match_case: bool = false,
regex: bool = false,
sub_dirs: bool = true,
auto_switch: bool = true,

/// The text of the search shown in the results.
searched: std.ArrayList(u8) = .empty,
state: State = .idle,
error_message: std.ArrayList(u8) = .empty,
files: std.ArrayList(FileGroup) = .empty,
matches: std.ArrayList(FileSearch.Match) = .empty,
selected: usize = 0,
scroll: usize = 0,
view_height: usize = 1,
width_method: text_layout.WidthMethod = .wcwidth,
/// False after the wheel scrolled the selection out of view.
follow_selection: bool = true,
/// The form's check boxes and the result rows as drawn last, and what the
/// left button went down on.
hits: mouse.Hits(Check, 8) = .{},
list_rect: mouse.Rect = .{},
pressed: ?Pressed = null,

const Check = enum { word, case, regex, sub_dirs, auto_switch };
const Pressed = union(enum) { field, check: Check };

pub const Mode = enum { form, results };
pub const Field = enum { text, dir, filter };
pub const State = enum { idle, searching, finished, canceled, limit, failed };

const FileGroup = struct {
    path: []u8,
    first: usize,
    count: usize = 0,
    expanded: bool = true,
};

const History = struct {
    items: std.ArrayList([]u8) = .empty,
    /// Position while browsing with Up/Down.
    index: ?usize = null,

    fn deinit(h: *History, allocator: Allocator) void {
        for (h.items.items) |item| allocator.free(item);
        h.items.deinit(allocator);
    }

    /// QComboBox::findText / addItem: appended if not there yet.
    fn add(h: *History, allocator: Allocator, text: []const u8) !void {
        h.index = null;
        for (h.items.items) |item| if (std.mem.eql(u8, item, text)) return;
        const copy = try allocator.dupe(u8, text);
        errdefer allocator.free(copy);
        try h.items.append(allocator, copy);
    }
};

pub const Action = union(enum) {
    none,
    start,
    cancel,
    current_folder,
    /// Index into `matches`.
    open: usize,
};

pub fn init(allocator: Allocator) !SearchPanel {
    var panel: SearchPanel = .{
        .allocator = allocator,
        .text_field = .init(allocator),
        .dir_field = .init(allocator),
        .filter_field = .init(allocator),
    };
    errdefer panel.deinit();
    for (default_filters) |filter| try panel.filter_history.add(allocator, filter);
    _ = try panel.filter_field.setText(default_filters[0]);
    return panel;
}

pub fn deinit(self: *SearchPanel) void {
    self.text_field.deinit();
    self.dir_field.deinit();
    self.filter_field.deinit();
    self.text_history.deinit(self.allocator);
    self.dir_history.deinit(self.allocator);
    self.filter_history.deinit(self.allocator);
    self.searched.deinit(self.allocator);
    self.error_message.deinit(self.allocator);
    self.clearResults();
    self.files.deinit(self.allocator);
    self.matches.deinit(self.allocator);
    self.* = undefined;
}

pub fn setClipboard(self: *SearchPanel, clipboard: *Clipboard) void {
    self.text_field.clipboard = clipboard;
    self.dir_field.clipboard = clipboard;
    self.filter_field.clipboard = clipboard;
}

pub fn setWidthMethod(self: *SearchPanel, method: text_layout.WidthMethod) void {
    self.width_method = method;
    self.text_field.width_method = method;
    self.dir_field.width_method = method;
    self.filter_field.width_method = method;
}

fn clearResults(self: *SearchPanel) void {
    for (self.files.items) |file| self.allocator.free(file.path);
    self.files.clearRetainingCapacity();
    for (self.matches.items) |match| self.allocator.free(match.text);
    self.matches.clearRetainingCapacity();
    self.selected = 0;
    self.scroll = 0;
}

/// FileSearch::setVisible(true) / activate: `selection` (the editor's
/// selected text) replaces the search text unless empty; with auto switch,
/// `editor_dir` replaces the directory. The search field gets the focus
/// with its text selected.
pub fn showForm(self: *SearchPanel, selection: []const u8, editor_dir: ?[]const u8, home: []const u8) !void {
    self.mode = .form;
    if (self.dir_field.value().len == 0) _ = try self.dir_field.setText(home);
    if (selection.len > 0) _ = try self.text_field.setText(selection);
    if (self.auto_switch) {
        if (editor_dir) |dir| _ = try self.dir_field.setText(dir);
    }
    self.field = .text;
    self.text_field.selectAll();
}

pub fn options(self: SearchPanel) FileSearch.Options {
    return .{
        .text = self.text_field.value(),
        .path = self.dir_field.value(),
        .filter = self.filter_field.value(),
        .match_word = self.match_word,
        .match_case = self.match_case,
        .regex = self.regex,
        .sub_dirs = self.sub_dirs,
    };
}

/// Called when a search starts (FileSearchManager::findStarted).
pub fn searchStarted(self: *SearchPanel) !void {
    try self.text_history.add(self.allocator, self.text_field.value());
    try self.dir_history.add(self.allocator, self.dir_field.value());
    self.clearResults();
    self.searched.clearRetainingCapacity();
    try self.searched.appendSlice(self.allocator, self.text_field.value());
    self.state = .searching;
    self.mode = .results;
}

/// FileSearchManager::findError.
pub fn searchFailed(self: *SearchPanel, message: []const u8) !void {
    self.clearResults();
    self.searched.clearRetainingCapacity();
    try self.searched.appendSlice(self.allocator, self.text_field.value());
    self.error_message.clearRetainingCapacity();
    try self.error_message.appendSlice(self.allocator, message);
    self.state = .failed;
    self.mode = .results;
}

/// Takes new results (and ownership of them) from FileSearch.poll.
pub fn addResults(self: *SearchPanel, files: []const []u8, matches: []const FileSearch.Match) !void {
    for (files) |path| {
        try self.files.append(self.allocator, .{ .path = path, .first = self.matches.items.len });
    }
    // Results arrive grouped by file, so a file's results start with its
    // first one.
    for (matches) |match| {
        const file = &self.files.items[match.file];
        if (file.count == 0) file.first = self.matches.items.len;
        file.count += 1;
        try self.matches.append(self.allocator, match);
    }
}

pub fn searchFinished(self: *SearchPanel, progress: FileSearch.Progress, canceled: bool) void {
    self.state = if (progress.stopped_at_limit) .limit else if (canceled) .canceled else .finished;
}

pub fn filePath(self: SearchPanel, match_index: usize) []const u8 {
    return self.files.items[self.matches.items[match_index].file].path;
}

// ---------------------------------------------------------------------------
// Keys
// ---------------------------------------------------------------------------

pub fn handleKey(self: *SearchPanel, key: Key) !Action {
    return switch (self.mode) {
        .form => self.formKey(key),
        .results => self.resultsKey(key),
    };
}

/// A press, a drag or a release in the panel (or after a press in it).
pub fn handleMouse(self: *SearchPanel, e: mouse.Event) !Action {
    return switch (self.mode) {
        .form => self.formMouse(e),
        .results => self.resultsMouse(e),
    };
}

fn formMouse(self: *SearchPanel, e: mouse.Event) !Action {
    switch (e.kind) {
        .press => {
            if (e.button != .left) return .none;
            self.pressed = null;
            const fields = [_]struct { *LineEdit, Field }{ .{ &self.text_field, .text }, .{ &self.dir_field, .dir }, .{ &self.filter_field, .filter } };
            for (fields) |f| {
                if (f[0].mousePress(e)) {
                    self.field = f[1];
                    self.pressed = .field;
                    return .none;
                }
            }
            if (self.hits.at(e)) |check| self.pressed = .{ .check = check };
        },
        .drag => if (self.pressed) |pressed| if (pressed == .field) self.focusedField().mouseDrag(e),
        .release => {
            const pressed = self.pressed orelse return .none;
            self.pressed = null;
            switch (pressed) {
                .field => {},
                .check => |check| if (self.hits.at(e) == check) return toggle(switch (check) {
                    .word => &self.match_word,
                    .case => &self.match_case,
                    .regex => &self.regex,
                    .sub_dirs => &self.sub_dirs,
                    .auto_switch => &self.auto_switch,
                }),
            }
        },
        .motion => {},
    }
    return .none;
}

/// SearchResultTreeView: a click selects a row, a click on a file's arrow
/// or a double click on it opens or closes it, a double click on a match
/// opens it, and the wheel scrolls.
fn resultsMouse(self: *SearchPanel, e: mouse.Event) !Action {
    const count = self.rowCount();
    if (e.isWheel()) {
        const lines = e.wheelLines();
        const target = @as(isize, @intCast(self.scroll)) + lines;
        self.scroll = @min(count -| self.view_height, @as(usize, @intCast(@max(0, target))));
        self.follow_selection = false;
        return .none;
    }
    if (e.kind != .press and e.kind != .drag) return .none;
    if (e.button != .left or !e.in(self.list_rect)) return .none;
    const index = self.scroll + @as(usize, @intCast(e.y(self.list_rect)));
    if (index >= count) return .none;
    self.selected = index;
    self.follow_selection = true;
    if (e.kind != .press) return .none;
    switch (self.rowAt(index).?) {
        .file => |i| if (e.clicks == 2 or e.x(self.list_rect) == 0) {
            self.files.items[i].expanded = !self.files.items[i].expanded;
        },
        .match => |m| if (e.clicks == 2) return .{ .open = m },
    }
    return .none;
}

pub fn paste(self: *SearchPanel, text: []const u8) !void {
    if (self.mode == .form) _ = try self.focusedField().insert(text);
}

fn focusedField(self: *SearchPanel) *LineEdit {
    return switch (self.field) {
        .text => &self.text_field,
        .dir => &self.dir_field,
        .filter => &self.filter_field,
    };
}

fn focusedHistory(self: *SearchPanel) *History {
    return switch (self.field) {
        .text => &self.text_history,
        .dir => &self.dir_history,
        .filter => &self.filter_history,
    };
}

/// The letters the panel takes with Alt, before the menu mnemonics.
pub const alt_keys = "wcrsudn";

fn formKey(self: *SearchPanel, key: Key) !Action {
    const alt: Key.Modifiers = .{ .alt = true };
    if (key.matches(Key.tab, .{})) {
        self.field = switch (self.field) {
            .text => .dir,
            .dir => .filter,
            .filter => .text,
        };
        return .none;
    }
    if (key.matches(Key.tab, .{ .shift = true })) {
        self.field = switch (self.field) {
            .text => .filter,
            .dir => .text,
            .filter => .dir,
        };
        return .none;
    }
    // The search and directory fields start the search (returnPressed).
    if (key.codepoint == Key.enter or key.codepoint == Key.kp_enter) {
        return if (self.field == .filter) .none else .start;
    }
    if (key.matches(Key.escape, .{})) {
        if (self.state != .idle) self.mode = .results;
        return .none;
    }
    if (key.matches(Key.up, .{}) or key.matches(Key.down, .{})) {
        try self.browseHistory(key.codepoint == Key.up);
        return .none;
    }
    if (key.matches('w', alt)) return toggle(&self.match_word);
    if (key.matches('c', alt)) return toggle(&self.match_case);
    if (key.matches('r', alt)) return toggle(&self.regex);
    if (key.matches('s', alt)) return toggle(&self.sub_dirs);
    if (key.matches('u', alt)) return toggle(&self.auto_switch);
    if (key.matches('d', alt)) return .current_folder;
    const result = try self.focusedField().handleKey(key);
    if (result == .changed) self.focusedHistory().index = null;
    return .none;
}

fn toggle(option: *bool) Action {
    option.* = !option.*;
    return .none;
}

fn browseHistory(self: *SearchPanel, up: bool) !void {
    const history = self.focusedHistory();
    const items = history.items.items;
    if (items.len == 0) return;
    const current = history.index orelse for (items, 0..) |item, i| {
        if (std.mem.eql(u8, item, self.focusedField().value())) break i;
    } else items.len;
    const next = if (up) current -| 1 else @min(current + 1, items.len - 1);
    history.index = next;
    _ = try self.focusedField().setText(items[next]);
}

pub fn setDirectory(self: *SearchPanel, dir: []const u8) !void {
    _ = try self.dir_field.setText(dir);
    self.field = .dir;
}

const Row = union(enum) {
    file: usize,
    match: usize,
};

fn rowCount(self: SearchPanel) usize {
    var n: usize = 0;
    for (self.files.items) |file| n += 1 + if (file.expanded) file.count else 0;
    return n;
}

fn rowAt(self: SearchPanel, index: usize) ?Row {
    var row: usize = 0;
    for (self.files.items, 0..) |file, i| {
        if (row == index) return .{ .file = i };
        row += 1;
        if (file.expanded) {
            if (index < row + file.count) return .{ .match = file.first + (index - row) };
            row += file.count;
        }
    }
    return null;
}

fn rowOfFile(self: SearchPanel, file_index: usize) usize {
    var row: usize = 0;
    for (self.files.items[0..file_index]) |file| row += 1 + if (file.expanded) file.count else 0;
    return row;
}

fn resultsKey(self: *SearchPanel, key: Key) !Action {
    if (key.matches(Key.escape, .{})) return if (self.state == .searching) .cancel else .none;
    if (key.matches('n', .{ .alt = true })) {
        self.mode = .form;
        self.field = .text;
        self.text_field.selectAll();
        return .none;
    }
    const count = self.rowCount();
    if (count == 0) return .none;
    self.follow_selection = true;
    const page = @max(self.view_height, 2) - 1;
    if (key.matches(Key.up, .{})) {
        self.selected -|= 1;
    } else if (key.matches(Key.down, .{})) {
        self.selected = @min(self.selected + 1, count - 1);
    } else if (key.matches(Key.page_up, .{})) {
        self.selected -|= page;
    } else if (key.matches(Key.page_down, .{})) {
        self.selected = @min(self.selected + page, count - 1);
    } else if (key.matches(Key.home, .{})) {
        self.selected = 0;
    } else if (key.matches(Key.end, .{})) {
        self.selected = count - 1;
    } else if (key.matches(Key.left, .{})) {
        switch (self.rowAt(self.selected).?) {
            .file => |i| self.files.items[i].expanded = false,
            .match => |m| self.selected = self.rowOfFile(self.matches.items[m].file),
        }
    } else if (key.matches(Key.right, .{})) {
        switch (self.rowAt(self.selected).?) {
            .file => |i| self.files.items[i].expanded = true,
            .match => {},
        }
    } else if (key.codepoint == Key.enter or key.codepoint == Key.kp_enter) {
        switch (self.rowAt(self.selected).?) {
            .file => |i| self.files.items[i].expanded = !self.files.items[i].expanded,
            .match => |m| return .{ .open = m },
        }
    }
    return .none;
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

pub fn draw(self: *SearchPanel, win: vaxis.Window, theme: Theme, focused: bool, arena: Allocator) !void {
    switch (self.mode) {
        .form => self.drawForm(win, theme, focused),
        .results => try self.drawResults(win, theme, focused, arena),
    }
}

fn drawForm(self: *SearchPanel, win: vaxis.Window, theme: Theme, focused: bool) void {
    const label_width: u16 = 12;
    const field_width = win.width -| label_width;
    const rows = [_]struct { label: []const u8, field: Field }{
        .{ .label = "Search for:", .field = .text },
        .{ .label = "Directory:", .field = .dir },
        .{ .label = "Filter:", .field = .filter },
    };
    var row: u16 = 0;
    for (rows) |r| {
        if (row >= win.height) return;
        _ = win.printSegment(.{ .text = r.label }, .{ .row_offset = row, .wrap = .none });
        const field: *LineEdit = switch (r.field) {
            .text => &self.text_field,
            .dir => &self.dir_field,
            .filter => &self.filter_field,
        };
        field.draw(win.child(.{ .x_off = label_width, .y_off = row, .width = field_width, .height = 1 }), theme, focused and self.field == r.field);
        row += 1;
    }
    if (row >= win.height) return;
    const checks = [_]struct { on: bool, label: []const u8 }{
        .{ .on = self.match_word, .label = "Match whole word Alt+W" },
        .{ .on = self.match_case, .label = "Match case Alt+C" },
        .{ .on = self.regex, .label = "Regular expression Alt+R" },
        .{ .on = self.sub_dirs, .label = "Scan subdirectories Alt+S" },
        .{ .on = self.auto_switch, .label = "Auto switch Alt+U" },
    };
    var col: u16 = 0;
    self.hits.clear();
    for (checks, std.enums.values(Check)) |c, id| {
        const needed = c.label.len + 6;
        if (col > 0 and col + needed > win.width) {
            row += 1;
            col = 0;
            if (row >= win.height) return;
        }
        const res = win.printSegment(.{ .text = if (c.on) "[x] " else "[ ] " }, .{ .row_offset = row, .col_offset = col, .wrap = .none });
        const res2 = win.printSegment(.{ .text = c.label }, .{ .row_offset = row, .col_offset = res.col, .wrap = .none });
        self.hits.add(.{ .x = win.x_off + col, .y = win.y_off + row, .width = res2.col -| col, .height = 1 }, id);
        col = res2.col + 2;
    }
    row += 1;
    if (row >= win.height) return;
    _ = win.printSegment(.{
        .text = "Enter search  Tab next field  Up/Down history  Alt+D current folder",
        .style = theme.line_number,
    }, .{ .row_offset = row, .wrap = .none });
}

fn drawResults(self: *SearchPanel, win: vaxis.Window, theme: Theme, focused: bool, arena: Allocator) !void {
    if (win.height == 0) return;
    const status: []const u8 = switch (self.state) {
        .idle => "",
        .searching => try std.fmt.allocPrint(arena, "Searching... {d} matches  (Esc cancels)", .{self.matches.items.len}),
        .finished => try std.fmt.allocPrint(arena, "{d} matches found.  Alt+N new search", .{self.matches.items.len}),
        .canceled => try std.fmt.allocPrint(arena, "Search was canceled. {d} matches.  Alt+N new search", .{self.matches.items.len}),
        .limit => try std.fmt.allocPrint(arena, "Stopped after {d} matches.  Alt+N new search", .{self.matches.items.len}),
        .failed => try std.fmt.allocPrint(arena, "Error: {s}  Alt+N new search", .{self.error_message.items}),
    };
    // Info row: the search on the left, its state on the right.
    const status_style = if (self.state == .failed) theme.message_error else theme.line_number;
    var info_width: u16 = win.width;
    if (status.len + 1 < win.width) {
        info_width = @intCast(win.width - status.len - 1);
        _ = win.printSegment(.{ .text = status, .style = status_style }, .{ .col_offset = @intCast(win.width - status.len), .wrap = .none });
    }
    const info = try std.fmt.allocPrint(arena, "Files on File System: {s}", .{self.searched.items});
    _ = win.child(.{ .width = info_width, .height = 1 }).printSegment(.{ .text = try text_layout.sanitize(arena, info), .style = .{ .bold = true } }, .{ .wrap = .none });

    const list_height: usize = win.height - 1;
    self.view_height = list_height;
    self.list_rect = .of(win.child(.{ .y_off = 1 }));
    const count = self.rowCount();
    if (count == 0 or list_height == 0) return;
    if (self.selected >= count) self.selected = count - 1;
    if (self.follow_selection) {
        if (self.selected < self.scroll) self.scroll = self.selected;
        if (self.selected >= self.scroll + list_height) self.scroll = self.selected - list_height + 1;
    }
    self.scroll = @min(self.scroll, count -| list_height);

    var screen_row: usize = 0;
    while (screen_row < list_height) : (screen_row += 1) {
        const index = self.scroll + screen_row;
        if (index >= count) break;
        const row_win = win.child(.{ .y_off = @intCast(screen_row + 1), .height = 1 });
        const is_selected = index == self.selected;
        const base: vaxis.Style = if (is_selected and focused) theme.selected else if (is_selected) .{ .reverse = false, .bold = true } else .{};
        if (is_selected and focused) row_win.fill(.{ .style = theme.selected });
        switch (self.rowAt(index).?) {
            .file => |i| {
                const file = self.files.items[i];
                const label = try std.fmt.allocPrint(arena, "{s} {s} ({d})", .{ if (file.expanded) "v" else ">", file.path, file.count });
                var style = base;
                style.bold = true;
                _ = row_win.printSegment(.{ .text = try text_layout.sanitize(arena, label), .style = style }, .{ .wrap = .none });
            },
            .match => |m| try self.drawMatch(row_win, self.matches.items[m], base, theme, arena),
        }
    }
}

fn drawMatch(self: *SearchPanel, win: vaxis.Window, match: FileSearch.Match, base: vaxis.Style, theme: Theme, arena: Allocator) !void {
    const prefix = try std.fmt.allocPrint(arena, "    {d}: ", .{match.line});
    _ = win.printSegment(.{ .text = prefix, .style = base }, .{ .wrap = .none });
    const text_win = win.child(.{ .x_off = @intCast(@min(prefix.len, win.width)) });
    if (text_win.width == 0) return;

    const line = match.text;
    // Keep the match on screen: start a third of the width before it.
    const match_column = text_layout.columnOf(line, match.column, self.width_method);
    const scroll = if (match_column + 4 > text_win.width) match_column -| text_win.width / 3 else 0;
    var column: usize = 0;
    var units = text_layout.UnitIterator.init(line);
    while (units.next()) |unit| {
        const width = unit.width(line, column, self.width_method);
        defer column += width;
        if (column < scroll) continue;
        if (column + width > scroll + text_win.width) break;
        var style = base;
        if (unit.start >= match.column and unit.start < match.column + match.len) style = theme.search_highlight;
        const x: u16 = @intCast(column - scroll);
        switch (unit.kind) {
            .grapheme => text_win.writeCell(x, 0, .{ .char = .{ .grapheme = unit.bytes(line), .width = @intCast(width) }, .style = style }),
            .tab => for (0..width) |i| text_win.writeCell(x + @as(u16, @intCast(i)), 0, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style }),
            .control, .invalid => {
                const placeholder: []const u8 = if (unit.kind == .control) text_layout.controlText(line[unit.start]) else text_layout.invalidText(line[unit.start]);
                for (placeholder, 0..) |*c, i| {
                    if (x + i >= text_win.width) break;
                    text_win.writeCell(x + @as(u16, @intCast(i)), 0, .{ .char = .{ .grapheme = c[0..1], .width = 1 }, .style = theme.special_char });
                }
            },
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn dupe(text: []const u8) ![]u8 {
    return testing.allocator.dupe(u8, text);
}

test "form fields, history and the result tree" {
    var panel: SearchPanel = try .init(testing.allocator);
    defer panel.deinit();

    try panel.showForm("needle", "src", "/home/u");
    try testing.expectEqualStrings("needle", panel.text_field.value());
    try testing.expectEqualStrings("src", panel.dir_field.value());
    try testing.expectEqualStrings("*.zig;*.zon", panel.filter_field.value());
    try testing.expectEqual(Action.start, try panel.handleKey(.{ .codepoint = Key.enter }));
    _ = try panel.handleKey(.{ .codepoint = Key.tab });
    _ = try panel.handleKey(.{ .codepoint = Key.tab });
    try testing.expectEqual(Action.none, try panel.handleKey(.{ .codepoint = Key.enter }));
    _ = try panel.handleKey(.{ .codepoint = Key.down });
    try testing.expectEqualStrings("*.go", panel.filter_field.value());

    try panel.searchStarted();
    try panel.addResults(&.{ try dupe("src/a.zig"), try dupe("src/b.zig") }, &.{
        .{ .file = 0, .line = 3, .column = 0, .len = 6, .text = try dupe("needle") },
        .{ .file = 0, .line = 9, .column = 2, .len = 6, .text = try dupe("x needle") },
        .{ .file = 1, .line = 1, .column = 0, .len = 6, .text = try dupe("needle") },
    });
    try testing.expectEqual(5, panel.rowCount());
    try testing.expectEqual(2, panel.files.items[1].first);
    _ = try panel.handleKey(.{ .codepoint = Key.down });
    _ = try panel.handleKey(.{ .codepoint = Key.down });
    try testing.expectEqual(Action{ .open = 1 }, try panel.handleKey(.{ .codepoint = Key.enter }));
    try testing.expectEqualStrings("src/a.zig", panel.filePath(1));
    _ = try panel.handleKey(.{ .codepoint = Key.left });
    try testing.expectEqual(0, panel.selected);
    _ = try panel.handleKey(.{ .codepoint = Key.enter });
    try testing.expectEqual(3, panel.rowCount());
    try testing.expectEqual(Action.cancel, try panel.handleKey(.{ .codepoint = Key.escape }));

    // The search text went into the history.
    _ = try panel.handleKey(.{ .codepoint = 'n', .mods = .{ .alt = true } });
    try testing.expectEqual(Mode.form, panel.mode);
    _ = try panel.text_field.setText("other");
    _ = try panel.handleKey(.{ .codepoint = Key.up });
    try testing.expectEqualStrings("needle", panel.text_field.value());
}
