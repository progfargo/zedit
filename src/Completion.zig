//! The code completion popup (LiteIDE's LiteCompleter and CodeCompleterEx)
//! with items from the language server.
//!
//! The server's items are filtered and sorted here as in LiteIDE's
//! CodeCompleterProxyModel with its default options (fuzzy, not case
//! sensitive); the popup shows up to ten rows, wraps at the ends, and
//! takes Enter, Tab, Escape, Shift+Tab, the arrows, PgUp/PgDn and
//! Ctrl+N/Ctrl+P while it is open.

const std = @import("std");
const vaxis = @import("vaxis");
const text_layout = @import("text_layout.zig");
const Theme = @import("theme.zig").Theme;
const mouse = @import("mouse.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;
const json = std.json;

const Completion = @This();

allocator: Allocator,
visible: bool = false,
/// Holds the items' strings; reset with each answer.
arena: std.heap.ArenaAllocator,
items: std.ArrayList(Item) = .empty,
/// Indices into `items` that match, in display order.
shown: std.ArrayList(usize) = .empty,
selected: usize = 0,
top: usize = 0,
/// The server may have more items than it sent; ask again as the word
/// grows.
incomplete: bool = false,
/// Whether the items are for a member (after a '.'): then a match need not
/// start at the beginning (CodeCompleterProxyModel without '^').
member: bool = false,
/// View > Options > Editor: fuzzy matching, and case sensitivity of the
/// other matching.
fuzzy: bool = true,
case_sensitive: bool = false,
/// The word the items are filtered by.
word: std.ArrayList(u8) = .empty,
/// Where the popup was drawn last, and the row the left button went down
/// on.
rect: mouse.Rect = .{},
pressed: ?usize = null,

pub const visible_rows = 10;

/// An LSP position, in the server's units.
pub const Position = struct { line: usize, character: usize };

pub const Edit = struct {
    start: Position,
    end: Position,
    text: []const u8,
};

pub const Item = struct {
    label: []const u8,
    detail: []const u8,
    kind: u8,
    /// What the item is matched and sorted by: filterText, else the label.
    filter: []const u8,
    /// The text to insert: textEdit.newText, insertText or the label.
    text: []const u8,
    snippet: bool,
    /// The textEdit's range, if any.
    range: ?struct { start: Position, end: Position },
    additional: []const Edit,

    pub fn isFunction(item: Item) bool {
        return isFunctionKind(item.kind);
    }
};

/// Methods, functions and constructors (CompletionItemKind 2, 3 and 4).
pub fn isFunctionKind(kind: u8) bool {
    return kind == 2 or kind == 3 or kind == 4;
}

/// Whether a function item takes parameters: from the text between the
/// parentheses of its expanded text, else from a detail such as
/// "fn () void" or "foo()".
pub fn hasParameters(text: []const u8, detail: []const u8) bool {
    if (std.mem.indexOfScalar(u8, text, '(')) |open| {
        const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return true;
        return close > open + 1;
    }
    return std.mem.indexOf(u8, detail, "()") == null;
}

pub const Action = enum {
    /// The popup used the key.
    consumed,
    /// Insert the selected item.
    accept,
    /// The popup closed.
    close,
    /// The key goes to the editor.
    pass,
};

pub fn init(allocator: Allocator) Completion {
    return .{ .allocator = allocator, .arena = .init(allocator) };
}

pub fn deinit(self: *Completion) void {
    self.arena.deinit();
    self.items.deinit(self.allocator);
    self.shown.deinit(self.allocator);
    self.word.deinit(self.allocator);
    self.* = undefined;
}

pub fn hide(self: *Completion) void {
    self.visible = false;
}

/// Drops the items, so the next completion asks the server again.
pub fn clear(self: *Completion) void {
    self.visible = false;
    self.items.clearRetainingCapacity();
    self.shown.clearRetainingCapacity();
    _ = self.arena.reset(.retain_capacity);
}

/// The selected item; still there right after `handleKey` returned
/// `.accept`.
pub fn selectedItem(self: Completion) ?Item {
    if (self.shown.items.len == 0) return null;
    return self.items.items[self.shown.items[self.selected]];
}

/// Takes the items of a `textDocument/completion` answer.
pub fn setItems(self: *Completion, result: json.Value, member: bool) !void {
    self.clear();
    self.member = member;
    const arena = self.arena.allocator();
    const list: []const json.Value = switch (result) {
        .array => |array| array.items,
        .object => |object| blk: {
            self.incomplete = if (object.get("isIncomplete")) |value| value == .bool and value.bool else false;
            const items = object.get("items") orelse break :blk &.{};
            break :blk if (items == .array) items.array.items else &.{};
        },
        else => &.{},
    };
    if (result == .array) self.incomplete = false;
    for (list) |value| {
        if (value != .object) continue;
        const object = value.object;
        const label = stringField(object, "label") orelse continue;
        var item: Item = .{
            .label = try arena.dupe(u8, label),
            .detail = try arena.dupe(u8, stringField(object, "detail") orelse ""),
            .kind = if (object.get("kind")) |kind| (if (kind == .integer) std.math.cast(u8, kind.integer) orelse 0 else 0) else 0,
            .filter = undefined,
            .text = undefined,
            .snippet = if (object.get("insertTextFormat")) |format| format == .integer and format.integer == 2 else false,
            .range = null,
            .additional = &.{},
        };
        item.filter = if (stringField(object, "filterText")) |filter_text| try arena.dupe(u8, filter_text) else item.label;
        item.text = if (stringField(object, "insertText")) |text| try arena.dupe(u8, text) else item.label;
        if (object.get("textEdit")) |edit| if (parseEdit(edit)) |parsed| {
            item.text = try arena.dupe(u8, parsed.text);
            item.range = .{ .start = parsed.start, .end = parsed.end };
        };
        if (object.get("additionalTextEdits")) |edits| if (edits == .array) {
            var additional: std.ArrayList(Edit) = .empty;
            for (edits.array.items) |edit| {
                const parsed = parseEdit(edit) orelse continue;
                try additional.append(arena, .{ .start = parsed.start, .end = parsed.end, .text = try arena.dupe(u8, parsed.text) });
            }
            item.additional = additional.items;
        };
        try self.items.append(self.allocator, item);
    }
}

fn stringField(object: json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn parseEdit(value: json.Value) ?Edit {
    if (value != .object) return null;
    const text = stringField(value.object, "newText") orelse return null;
    // An InsertReplaceEdit gives the range to insert into as "insert".
    const range = value.object.get("range") orelse value.object.get("insert") orelse return null;
    if (range != .object) return null;
    const start = parsePosition(range.object.get("start")) orelse return null;
    const end = parsePosition(range.object.get("end")) orelse return null;
    return .{ .start = start, .end = end, .text = text };
}

fn parsePosition(value: ?json.Value) ?Position {
    const position = value orelse return null;
    if (position != .object) return null;
    const line = position.object.get("line") orelse return null;
    const character = position.object.get("character") orelse return null;
    if (line != .integer or character != .integer) return null;
    return .{
        .line = std.math.cast(usize, line.integer) orelse return null,
        .character = std.math.cast(usize, character.integer) orelse return null,
    };
}

/// Filters the items by `word` and shows the popup unless nothing matches
/// or the selected item is exactly the word (LiteCompleter::startCompleter).
pub fn filter(self: *Completion, word: []const u8) !void {
    self.word.clearRetainingCapacity();
    try self.word.appendSlice(self.allocator, word);
    self.shown.clearRetainingCapacity();
    var others: std.ArrayList(usize) = .empty;
    defer others.deinit(self.allocator);
    for (self.items.items, 0..) |item, i| {
        if (word.len == 0) {
            try self.shown.append(self.allocator, i);
        } else if (!self.fuzzy) {
            if (prefixMatch(item.filter, word, self.case_sensitive)) try self.shown.append(self.allocator, i);
        } else if (fuzzyMatch(item.filter, word)) |position| {
            if (position == 0) {
                try self.shown.append(self.allocator, i);
            } else if (self.member) {
                try others.append(self.allocator, i);
            }
        }
    }
    const context: SortContext = .{ .items = self.items.items, .prefix = word };
    std.sort.insertion(usize, self.shown.items, context, SortContext.lessThan);
    std.sort.insertion(usize, others.items, context, SortContext.lessThan);
    try self.shown.appendSlice(self.allocator, others.items);

    if (self.shown.items.len == 0) {
        self.visible = false;
        return;
    }
    self.selectPrefix(word);
    if (word.len > 0 and std.mem.eql(u8, self.items.items[self.shown.items[self.selected]].filter, word)) {
        self.visible = false;
        return;
    }
    self.visible = true;
}

/// LiteCompleter::showPopup: the first item that starts with the word,
/// preferring one equal to it, case ignored.
fn selectPrefix(self: *Completion, word: []const u8) void {
    self.selected = 0;
    self.top = 0;
    if (word.len == 0) return;
    var found = false;
    for (self.shown.items, 0..) |index, row| {
        const text = self.items.items[index].filter;
        if (startsWithIgnoreCase(text, word)) {
            if (text.len == word.len) {
                self.selected = row;
                break;
            }
            if (!found) self.selected = row;
            found = true;
        } else if (found) break;
    }
    self.scrollToSelection();
}

/// Where the fuzzy pattern of CodeCompleterProxyModel matches: each
/// character of `word` in order, case ignored, separated only by letters,
/// digits and '_'. Returns the position of the first match.
pub fn fuzzyMatch(text: []const u8, word: []const u8) ?usize {
    if (word.len == 0) return 0;
    // The pattern is only built for words that start like an identifier.
    if (!(std.ascii.isAlphabetic(word[0]) or word[0] == '_')) return null;
    var start: usize = 0;
    while (start < text.len) : (start += 1) {
        if (std.ascii.toLower(text[start]) != std.ascii.toLower(word[0])) continue;
        var i = start + 1;
        var matched: usize = 1;
        while (matched < word.len and i < text.len) {
            if (std.ascii.toLower(text[i]) == std.ascii.toLower(word[matched])) {
                matched += 1;
                i += 1;
            } else if (isWordChar(text[i])) {
                i += 1;
            } else break;
        }
        if (matched == word.len) return start;
    }
    return null;
}

/// CodeCompleterProxyModel's matching without fuzzy: the word at the start
/// of the text, where each character after the first may also begin a
/// later part of a camelCase or snake_case name. Case insensitive, a
/// character may skip lowercase letters, digits and '_' to match its
/// uppercase form, or skip a run of letters and digits ending in '_' to
/// match its lowercase form; case sensitive, an uppercase character does
/// the first and any other the second.
pub fn prefixMatch(text: []const u8, word: []const u8, case_sensitive: bool) bool {
    if (word.len == 0) return true;
    if (text.len == 0) return false;
    const first_ok = if (case_sensitive) text[0] == word[0] else std.ascii.toLower(text[0]) == std.ascii.toLower(word[0]);
    if (!first_ok) return false;
    return matchRest(text, 1, word, 1, case_sensitive);
}

fn matchRest(text: []const u8, pos: usize, word: []const u8, index: usize, case_sensitive: bool) bool {
    if (index == word.len) return true;
    const c = word[index];
    const upper = std.ascii.toUpper(c);
    const lower = std.ascii.toLower(c);
    const try_upper = !case_sensitive or std.ascii.isUpper(c);
    const try_lower = !case_sensitive or !std.ascii.isUpper(c);
    const upper_target = if (case_sensitive) c else upper;
    const lower_target = if (case_sensitive) c else lower;
    if (try_upper) {
        // [a-z0-9_]* then the uppercase character.
        var i = pos;
        while (i < text.len) : (i += 1) {
            if (text[i] == upper_target and matchRest(text, i + 1, word, index + 1, case_sensitive)) return true;
            if (!(std.ascii.isLower(text[i]) or std.ascii.isDigit(text[i]) or text[i] == '_')) break;
        }
    }
    if (try_lower) {
        // The lowercase character right away, or after [a-zA-Z0-9]*_.
        if (pos < text.len and text[pos] == lower_target and matchRest(text, pos + 1, word, index + 1, case_sensitive)) return true;
        var i = pos;
        while (i < text.len) : (i += 1) {
            if (text[i] == '_') {
                if (i + 1 < text.len and text[i + 1] == lower_target and matchRest(text, i + 2, word, index + 1, case_sensitive)) return true;
            }
            if (!std.ascii.isAlphanumeric(text[i])) break;
        }
    }
    return false;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

/// ContentLessThan (from Qt Creator, as LiteIDE uses it): continuations of
/// the prefix first, then case-insensitive order with numbers compared by
/// value and '_' after other characters.
const SortContext = struct {
    items: []const Item,
    prefix: []const u8,

    fn lessThan(context: SortContext, a_index: usize, b_index: usize) bool {
        const a = context.items[a_index].filter;
        const b = context.items[b_index].filter;
        if (context.prefix.len > 0) {
            const a_lower = startsWithIgnoreCase(a, context.prefix);
            const b_lower = startsWithIgnoreCase(b, context.prefix);
            if (a_lower != b_lower) return a_lower;
            const a_exact = std.mem.startsWith(u8, a, context.prefix);
            const b_exact = std.mem.startsWith(u8, b, context.prefix);
            if (a_exact != b_exact) return a_exact;
        }
        if (std.ascii.eqlIgnoreCase(a, b)) return naturalLess(a, b, false);
        return naturalLess(a, b, true);
    }
};

fn charLess(a: u8, b: u8) bool {
    if (a == '_') return false;
    if (b == '_') return true;
    return a < b;
}

/// ContentLessThan::lessThan, on the lowercased strings when `fold`.
fn naturalLess(a: []const u8, b: []const u8, fold: bool) bool {
    const State = enum { letter, smaller_number, bigger_number };
    var state: State = .letter;
    var i: usize = 0;
    while (i < a.len and i < b.len) : (i += 1) {
        const ca = if (fold) std.ascii.toLower(a[i]) else a[i];
        const cb = if (fold) std.ascii.toLower(b[i]) else b[i];
        if (ca == cb) continue;
        if (state != .letter) {
            if (!std.ascii.isDigit(ca) or !std.ascii.isDigit(cb)) break;
        } else if (std.ascii.isDigit(ca) and std.ascii.isDigit(cb)) {
            state = if (charLess(ca, cb)) .smaller_number else .bigger_number;
        } else {
            return charLess(ca, cb);
        }
    }
    if (state == .letter) return i == a.len and i != b.len;
    if (i < a.len and std.ascii.isDigit(a[i])) return false;
    if (i < b.len and std.ascii.isDigit(b[i])) return true;
    return state == .smaller_number;
}

pub fn handleKey(self: *Completion, key: Key) Action {
    const count = self.shown.items.len;
    if (count == 0) return .pass;
    if (key.matches('n', .{ .ctrl = true }) or key.matches('p', .{ .ctrl = true })) {
        self.selected = if (key.matches('n', .{ .ctrl = true })) (self.selected + 1) % count else (self.selected + count - 1) % count;
        self.scrollToSelection();
        return .consumed;
    }
    if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{})) {
        self.selected = if (self.selected == 0) count - 1 else self.selected - 1;
        self.scrollToSelection();
        return .consumed;
    }
    if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{})) {
        self.selected = if (self.selected + 1 == count) 0 else self.selected + 1;
        self.scrollToSelection();
        return .consumed;
    }
    if (key.matchesAny(&.{ Key.page_up, Key.kp_page_up }, .{})) {
        self.selected -|= visible_rows - 1;
        self.scrollToSelection();
        return .consumed;
    }
    if (key.matchesAny(&.{ Key.page_down, Key.kp_page_down }, .{})) {
        self.selected = @min(self.selected + visible_rows - 1, count - 1);
        self.scrollToSelection();
        return .consumed;
    }
    if (key.matchesAny(&.{ Key.enter, Key.kp_enter, Key.tab }, .{})) {
        self.visible = false;
        return .accept;
    }
    if (key.matches(Key.escape, .{}) or key.matches(Key.tab, .{ .shift = true })) {
        self.visible = false;
        return .close;
    }
    return .pass;
}

fn scrollToSelection(self: *Completion) void {
    if (self.selected < self.top) self.top = self.selected;
    if (self.selected >= self.top + visible_rows) self.top = self.selected + 1 - visible_rows;
}

/// Draws the popup with its top left corner at (`x`, `y`) of `screen`, or
/// above row `y` - 1 when it does not fit below.
pub const MouseAction = enum { none, accept, hide };

pub fn containsMouse(self: Completion, e: mouse.Event) bool {
    return e.in(self.rect);
}

/// The popup (QCompleter's) hides on a press outside it, which goes
/// nowhere else. Inside, a press selects an item and a click on it (the
/// release on the same item) inserts it; the wheel scrolls.
pub fn handleMouse(self: *Completion, e: mouse.Event) MouseAction {
    const count = self.shown.items.len;
    if (e.isWheel()) {
        if (!self.containsMouse(e)) return .none;
        const target = @as(isize, @intCast(self.top)) + e.wheelLines();
        self.top = @min(count -| visible_rows, @as(usize, @intCast(@max(0, target))));
        return .none;
    }
    switch (e.kind) {
        .press => {
            self.pressed = null;
            if (!self.containsMouse(e)) return .hide;
            if (e.button != .left) return .none;
            const index = self.itemAt(e) orelse return .none;
            self.selected = index;
            self.pressed = index;
        },
        .drag => if (self.pressed != null) if (self.itemAt(e)) |index| {
            self.selected = index;
            self.pressed = index;
        },
        .release => {
            const pressed = self.pressed orelse return .none;
            self.pressed = null;
            if (self.itemAt(e) == pressed) return .accept;
        },
        .motion => {},
    }
    return .none;
}

fn itemAt(self: Completion, e: mouse.Event) ?usize {
    if (!self.containsMouse(e)) return null;
    const index = self.top + @as(usize, @intCast(e.y(self.rect)));
    return if (index < self.shown.items.len) index else null;
}

pub fn draw(self: *Completion, screen: vaxis.Window, x: i17, y: i17, theme: Theme, arena: Allocator) !void {
    const count = self.shown.items.len;
    if (!self.visible or count == 0) return;
    const rows: u16 = @intCast(@min(count, visible_rows));
    var label_width: usize = 0;
    var detail_width: usize = 0;
    const end = @min(count, self.top + rows);
    for (self.shown.items[self.top..end]) |index| {
        const item = self.items.items[index];
        label_width = @max(label_width, item.label.len);
        detail_width = @max(detail_width, item.detail.len);
    }
    const kind_width = 9;
    var width: usize = 1 + kind_width + label_width + (if (detail_width > 0) 2 + detail_width else 0) + 1;
    width = @min(width, @max(@as(usize, 20), screen.width / 2), screen.width);
    const w: u16 = @intCast(width);
    var top = y;
    if (y + rows > screen.height) top = y - 1 - @as(i17, rows);
    if (top < 0) top = 0;
    const left: i17 = @max(0, @min(x, @as(i17, screen.width) - w));
    const box = screen.child(.{ .x_off = left, .y_off = top, .width = w, .height = rows });
    self.rect = .of(box);
    box.fill(.{ .style = theme.input });
    for (self.shown.items[self.top..end], 0..) |index, row_index| {
        const item = self.items.items[index];
        const selected = self.top + row_index == self.selected;
        const style = if (selected) theme.selected else theme.input;
        const row = box.child(.{ .y_off = @intCast(row_index), .height = 1 });
        row.fill(.{ .style = style });
        var dim = theme.line_number;
        dim.bg = style.bg;
        if (selected) dim = style;
        _ = row.printSegment(.{ .text = kindName(item.kind), .style = dim }, .{ .col_offset = 1, .wrap = .none });
        const label = try text_layout.sanitize(arena, item.label);
        const res = row.printSegment(.{ .text = label, .style = style }, .{ .col_offset = 1 + kind_width, .wrap = .none });
        if (item.detail.len > 0) {
            const detail = try text_layout.sanitize(arena, item.detail);
            _ = row.printSegment(.{ .text = detail, .style = dim }, .{ .col_offset = @intCast(@max(res.col + 2, 1 + kind_width + label_width + 2)), .wrap = .none });
        }
    }
}

/// LSP's CompletionItemKind, as a short word.
fn kindName(kind: u8) []const u8 {
    const names = [_][]const u8{
        "",      "text",      "method", "function", "ctor",   "field", "variable", "class",
        "iface", "module",    "prop",   "unit",     "value",  "enum",  "keyword",  "snippet",
        "color", "file",      "ref",    "folder",   "member", "const", "struct",   "event",
        "op",    "typeparam",
    };
    return if (kind < names.len) names[kind] else "";
}

/// Snippet text expanded: the placeholders' text kept, and the range of the
/// first tab stop (or of `$0`, else the end) to select.
pub const Expanded = struct {
    text: []u8,
    select_start: usize,
    select_end: usize,
};

/// Expands LSP snippet syntax: `$1`, `${1}`, `${1:text}` (nested),
/// `${1|a,b|}` (the first choice), `$name` and `${name:default}`, and the
/// escapes `\$`, `\}` and `\\`.
pub fn expandSnippet(allocator: Allocator, snippet: []const u8) !Expanded {
    var parser: SnippetParser = .{ .source = snippet, .allocator = allocator };
    defer parser.stops.deinit(allocator);
    errdefer parser.out.deinit(allocator);
    try parser.parse(false);
    var best: ?Stop = null;
    var zero: ?Stop = null;
    for (parser.stops.items) |stop| {
        if (stop.number == 0) {
            if (zero == null) zero = stop;
        } else if (best == null or stop.number < best.?.number) {
            best = stop;
        }
    }
    const end = parser.out.items.len;
    const chosen = best orelse zero orelse Stop{ .number = 0, .start = end, .end = end };
    return .{ .text = try parser.out.toOwnedSlice(allocator), .select_start = chosen.start, .select_end = chosen.end };
}

const Stop = struct { number: usize, start: usize, end: usize };

const SnippetParser = struct {
    source: []const u8,
    i: usize = 0,
    allocator: Allocator,
    out: std.ArrayList(u8) = .empty,
    stops: std.ArrayList(Stop) = .empty,

    /// Parses until the end, or until an unescaped '}' when `nested`.
    fn parse(p: *SnippetParser, nested: bool) Allocator.Error!void {
        while (p.i < p.source.len) {
            const c = p.source[p.i];
            if (c == '\\' and p.i + 1 < p.source.len and std.mem.indexOfScalar(u8, "$}\\", p.source[p.i + 1]) != null) {
                try p.out.append(p.allocator, p.source[p.i + 1]);
                p.i += 2;
            } else if (nested and c == '}') {
                return;
            } else if (c == '$') {
                try p.dollar();
            } else {
                try p.out.append(p.allocator, c);
                p.i += 1;
            }
        }
    }

    fn dollar(p: *SnippetParser) !void {
        const start = p.i;
        p.i += 1;
        if (p.i < p.source.len and std.ascii.isDigit(p.source[p.i])) {
            const stop_number = p.number();
            try p.stops.append(p.allocator, .{ .number = stop_number, .start = p.out.items.len, .end = p.out.items.len });
            return;
        }
        if (p.i < p.source.len and isVariableStart(p.source[p.i])) {
            // An unknown variable expands to nothing.
            while (p.i < p.source.len and isWordChar(p.source[p.i])) p.i += 1;
            return;
        }
        if (p.i < p.source.len and p.source[p.i] == '{') {
            p.i += 1;
            if (p.i < p.source.len and std.ascii.isDigit(p.source[p.i])) {
                const stop_number = p.number();
                const text_start = p.out.items.len;
                if (p.i < p.source.len and p.source[p.i] == ':') {
                    p.i += 1;
                    try p.parse(true);
                } else if (p.i < p.source.len and p.source[p.i] == '|') {
                    p.i += 1;
                    try p.choice();
                }
                if (p.i < p.source.len and p.source[p.i] == '}') p.i += 1;
                try p.stops.append(p.allocator, .{ .number = stop_number, .start = text_start, .end = p.out.items.len });
                return;
            }
            if (p.i < p.source.len and isVariableStart(p.source[p.i])) {
                while (p.i < p.source.len and isWordChar(p.source[p.i])) p.i += 1;
                if (p.i < p.source.len and p.source[p.i] == ':') {
                    p.i += 1;
                    try p.parse(true);
                } else {
                    while (p.i < p.source.len and p.source[p.i] != '}') p.i += 1;
                }
                if (p.i < p.source.len and p.source[p.i] == '}') p.i += 1;
                return;
            }
        }
        // Not a snippet construct: the text as it is.
        try p.out.appendSlice(p.allocator, p.source[start..p.i]);
    }

    /// The first choice of `a,b|}`; leaves `i` at the '}'.
    fn choice(p: *SnippetParser) !void {
        var first = true;
        while (p.i < p.source.len) {
            const c = p.source[p.i];
            if (c == '\\' and p.i + 1 < p.source.len) {
                if (first) try p.out.append(p.allocator, p.source[p.i + 1]);
                p.i += 2;
            } else if (c == ',') {
                first = false;
                p.i += 1;
            } else if (c == '|') {
                p.i += 1;
                return;
            } else {
                if (first) try p.out.append(p.allocator, c);
                p.i += 1;
            }
        }
    }

    fn number(p: *SnippetParser) usize {
        var value: usize = 0;
        while (p.i < p.source.len and std.ascii.isDigit(p.source[p.i])) : (p.i += 1) {
            value = value *| 10 +| (p.source[p.i] - '0');
        }
        return value;
    }

    fn isVariableStart(c: u8) bool {
        return std.ascii.isAlphabetic(c) or c == '_';
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "fuzzyMatch follows the fuzzy pattern" {
    try testing.expectEqual(0, fuzzyMatch("appendSlice", "aps"));
    try testing.expectEqual(0, fuzzyMatch("AppendSlice", "app"));
    try testing.expectEqual(4, fuzzyMatch("the_append", "app"));
    try testing.expectEqual(null, fuzzyMatch("a.b", "ab"));
    try testing.expectEqual(null, fuzzyMatch("append", "x"));
    try testing.expectEqual(null, fuzzyMatch("append", "1"));
}

test "filter sorts continuations first and selects the prefix" {
    var completion = init(testing.allocator);
    defer completion.deinit();
    const parsed = try json.parseFromSlice(json.Value, testing.allocator,
        \\{"isIncomplete":false,"items":[
        \\ {"label":"print","kind":3},
        \\ {"label":"append_slice","kind":2,"detail":"fn"},
        \\ {"label":"appendSlice","kind":2},
        \\ {"label":"item10"},{"label":"item9"},
        \\ {"label":"apple","textEdit":{"range":{"start":{"line":0,"character":1},"end":{"line":0,"character":3}},"newText":"apple()"}}
        \\]}
    , .{});
    defer parsed.deinit();
    try completion.setItems(parsed.value, false);
    try testing.expectEqual(6, completion.items.items.len);
    try testing.expectEqualStrings("apple()", completion.items.items[5].text);
    try testing.expectEqual(1, completion.items.items[5].range.?.start.character);

    try completion.filter("ap");
    try testing.expect(completion.visible);
    var labels: [3][]const u8 = undefined;
    for (completion.shown.items, 0..) |index, i| labels[i] = completion.items.items[index].label;
    try testing.expectEqual(3, completion.shown.items.len);
    try testing.expectEqualStrings("appendSlice", labels[0]);
    try testing.expectEqualStrings("append_slice", labels[1]);
    try testing.expectEqualStrings("apple", labels[2]);

    try completion.filter("item");
    try testing.expectEqualStrings("item9", completion.selectedItem().?.label);
    // The selected item equal to the word closes the popup.
    try completion.filter("print");
    try testing.expect(!completion.visible);
    try completion.filter("zzz");
    try testing.expect(!completion.visible);
}

test "hasParameters" {
    try testing.expect(hasParameters("eql(comptime T: type)", ""));
    try testing.expect(!hasParameters("deinit()", ""));
    try testing.expect(!hasParameters("deinit", "fn () void"));
    try testing.expect(hasParameters("init", "fn (a: u8) void"));
    try testing.expect(hasParameters("f", "int"));
}

test "expandSnippet" {
    const cases = [_]struct { []const u8, []const u8, usize, usize }{
        .{ "foo(${1:a: u8}, ${2:b})", "foo(a: u8, b)", 4, 9 },
        .{ "foo()$0", "foo()", 5, 5 },
        .{ "bar($1)", "bar()", 4, 4 },
        .{ "x ${1|one,two|} \\$y", "x one $y", 2, 5 },
        .{ "${1:outer ${2:inner}}", "outer inner", 0, 11 },
        .{ "$TM_SELECTED_TEXT${HOME:home}", "home", 4, 4 },
        .{ "plain $ text", "plain $ text", 12, 12 },
    };
    for (cases) |case| {
        const expanded = try expandSnippet(testing.allocator, case[0]);
        defer testing.allocator.free(expanded.text);
        try testing.expectEqualStrings(case[1], expanded.text);
        try testing.expectEqual(case[2], expanded.select_start);
        try testing.expectEqual(case[3], expanded.select_end);
    }
}

test "matching without fuzzy follows camelCase and snake_case" {
    try testing.expect(prefixMatch("indexOf", "iO", false));
    try testing.expect(prefixMatch("indexOf", "io", false));
    try testing.expect(prefixMatch("index_of", "io", false));
    try testing.expect(prefixMatch("index_of", "ind", false));
    try testing.expect(!prefixMatch("findIndex", "ind", false));
    try testing.expect(prefixMatch("IndexOf", "index", false));
    try testing.expect(!prefixMatch("IndexOf", "index", true));
    try testing.expect(prefixMatch("indexOf", "iO", true));
    try testing.expect(!prefixMatch("indexOf", "io", true));
    try testing.expect(prefixMatch("index_of", "io", true));
    try testing.expect(prefixMatch("anything", "", true));
}
