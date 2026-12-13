//! Splits a line into the units the cursor moves over and maps between byte
//! indexes and screen columns.
//!
//! A unit is one of:
//!   - a grapheme cluster (what a user perceives as one character, e.g. "e"
//!     followed by a combining accent, or an emoji with a skin-tone modifier),
//!   - a tab, which extends to the next tab stop,
//!   - a control character, shown in caret notation ("^M"),
//!   - a byte that is not valid UTF-8, shown as "<FF>".

const std = @import("std");
const vaxis = @import("vaxis");

pub const WidthMethod = vaxis.gwidth.Method;

pub const tab_width = 4;

pub const Unit = struct {
    start: usize,
    end: usize,
    kind: Kind,

    pub const Kind = enum { grapheme, tab, control, invalid };

    pub fn bytes(unit: Unit, line: []const u8) []const u8 {
        return line[unit.start..unit.end];
    }

    /// Number of screen columns the unit occupies when it starts at `column`.
    pub fn width(unit: Unit, line: []const u8, column: usize, method: WidthMethod) usize {
        return switch (unit.kind) {
            .tab => tab_width - column % tab_width,
            .control => 2,
            .invalid => 4,
            // A zero-width grapheme (e.g. a lone combining mark at the start
            // of a line) still needs a cell so the cursor can sit on it.
            .grapheme => @max(1, vaxis.gwidth.gwidth(unit.bytes(line), method)),
        };
    }
};

pub const UnitIterator = struct {
    line: []const u8,
    index: usize = 0,
    /// Grapheme segmentation runs over maximal stretches of valid, printable
    /// UTF-8. `run_end` is the end of the current stretch.
    run_start: usize = 0,
    run_end: usize = 0,
    graphemes: ?vaxis.unicode.GraphemeIterator = null,

    pub fn init(line: []const u8) UnitIterator {
        return .{ .line = line };
    }

    pub fn next(self: *UnitIterator) ?Unit {
        const line = self.line;
        const i = self.index;
        if (i >= line.len) return null;

        if (i >= self.run_end) {
            self.graphemes = null;
            const byte = line[i];
            if (byte == '\t') return self.single(.tab);
            if (isControl(byte)) return self.single(.control);

            const end = printableRunEnd(line, i);
            if (end == i) return self.single(.invalid);
            self.run_start = i;
            self.run_end = end;
            self.graphemes = vaxis.unicode.graphemeIterator(line[i..end]);
        }

        const grapheme = self.graphemes.?.next().?;
        const start = self.run_start + grapheme.start;
        const end = start + grapheme.len;
        self.index = end;
        return .{ .start = start, .end = end, .kind = .grapheme };
    }

    fn single(self: *UnitIterator, kind: Unit.Kind) Unit {
        const start = self.index;
        self.index += 1;
        return .{ .start = start, .end = start + 1, .kind = kind };
    }
};

fn isControl(byte: u8) bool {
    return byte < 0x20 or byte == 0x7f;
}

/// End of the stretch of valid UTF-8 without control characters that starts
/// at `start`.
fn printableRunEnd(line: []const u8, start: usize) usize {
    var i = start;
    while (i < line.len) {
        const byte = line[i];
        if (isControl(byte)) break;
        const len = std.unicode.utf8ByteSequenceLength(byte) catch break;
        if (i + len > line.len) break;
        const codepoint = std.unicode.utf8Decode(line[i..][0..len]) catch break;
        // C1 control characters (U+0080..U+009F) are not printable either.
        if (codepoint >= 0x80 and codepoint < 0xa0) break;
        i += len;
    }
    return i;
}

/// Start of the unit after the one containing `index`.
pub fn nextBoundary(line: []const u8, index: usize) usize {
    var units = UnitIterator.init(line);
    while (units.next()) |unit| {
        if (unit.end > index) return unit.end;
    }
    return line.len;
}

/// Start of the unit before `index`.
pub fn prevBoundary(line: []const u8, index: usize) usize {
    var previous: usize = 0;
    var units = UnitIterator.init(line);
    while (units.next()) |unit| {
        if (unit.start >= index) break;
        previous = unit.start;
    }
    return previous;
}

/// Screen column at which the unit starting at byte `index` is drawn.
pub fn columnOf(line: []const u8, index: usize, method: WidthMethod) usize {
    var column: usize = 0;
    var units = UnitIterator.init(line);
    while (units.next()) |unit| {
        if (unit.start >= index) break;
        column += unit.width(line, column, method);
    }
    return column;
}

/// Byte index of the unit drawn at screen column `target`, or the end of the
/// line if it is shorter.
pub fn indexAtColumn(line: []const u8, target: usize, method: WidthMethod) usize {
    var column: usize = 0;
    var units = UnitIterator.init(line);
    while (units.next()) |unit| {
        const next_column = column + unit.width(line, column, method);
        if (next_column > target) return unit.start;
        column = next_column;
    }
    return line.len;
}

/// QTextLine::xToCursor with FuzzyHit: the byte index of the cursor
/// position nearest to screen column `target`, so a click on the right half
/// of a wide character or a tab lands after it.
pub fn cursorAtColumn(line: []const u8, target: usize, method: WidthMethod) usize {
    var column: usize = 0;
    var units = UnitIterator.init(line);
    while (units.next()) |unit| {
        const width = unit.width(line, column, method);
        if (target < column + width) {
            return if ((target - column) * 2 >= width and width > 1) unit.end else unit.start;
        }
        column += width;
    }
    return line.len;
}

/// Width of the unit starting at `index`, or 1 at the end of the line.
pub fn widthAt(line: []const u8, index: usize, method: WidthMethod) usize {
    var column: usize = 0;
    var units = UnitIterator.init(line);
    while (units.next()) |unit| {
        const w = unit.width(line, column, method);
        if (unit.start == index) return w;
        column += w;
    }
    return 1;
}

/// Qt's word boundaries (QTextLayout::nextCursorPosition with SkipWords): a
/// run of word characters or of separators, then any whitespace, within one
/// line.
pub fn wordRight(line: []const u8, col: usize) usize {
    var i = col;
    if (i < line.len and isWordSeparator(line[i])) {
        while (i < line.len and isWordSeparator(line[i])) i += 1;
    } else {
        while (i < line.len and !isBlank(line[i]) and !isWordSeparator(line[i])) i += 1;
    }
    while (i < line.len and isBlank(line[i])) i += 1;
    return i;
}

/// QTextLayout::previousCursorPosition with SkipWords.
pub fn wordLeft(line: []const u8, col: usize) usize {
    var i = col;
    while (i > 0 and isBlank(line[i - 1])) i -= 1;
    if (i > 0 and isWordSeparator(line[i - 1])) {
        while (i > 0 and isWordSeparator(line[i - 1])) i -= 1;
    } else {
        while (i > 0 and !isBlank(line[i - 1]) and !isWordSeparator(line[i - 1])) i -= 1;
    }
    return i;
}

/// QTextEngine::atWordSeparator.
pub fn isWordSeparator(c: u8) bool {
    return std.mem.indexOfScalar(u8, ".,?!@#$:;-<>[](){}=/+%&^*'\"`~|\\", c) != null;
}

pub fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

pub fn leadingWhitespace(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return line[0..i];
}

/// Returns a copy of `bytes` that is safe to send to the terminal: control
/// characters and invalid UTF-8 are replaced by their visible escapes.
pub fn sanitize(allocator: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var units = UnitIterator.init(bytes);
    while (units.next()) |unit| {
        switch (unit.kind) {
            .grapheme => try out.appendSlice(allocator, unit.bytes(bytes)),
            .tab => try out.append(allocator, ' '),
            .control => try out.appendSlice(allocator, controlText(bytes[unit.start])),
            .invalid => try out.appendSlice(allocator, invalidText(bytes[unit.start])),
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Caret notation for a control character: "^@" for 0x00, "^?" for 0x7f.
pub fn controlText(byte: u8) *const [2]u8 {
    return &control_table[if (byte == 0x7f) 32 else byte];
}

/// "<XX>" for a byte that is not valid UTF-8.
pub fn invalidText(byte: u8) *const [4]u8 {
    return &invalid_table[byte];
}

const control_table: [33][2]u8 = blk: {
    var table: [33][2]u8 = undefined;
    for (0..32) |i| table[i] = .{ '^', '@' + i };
    table[32] = .{ '^', '?' };
    break :blk table;
};

const invalid_table: [256][4]u8 = blk: {
    var table: [256][4]u8 = undefined;
    const hex = "0123456789ABCDEF";
    for (0..256) |i| table[i] = .{ '<', hex[i >> 4], hex[i & 0xf], '>' };
    break :blk table;
};

const testing = std.testing;

test "a combining accent belongs to its base character" {
    const line = "ae\u{301}b"; // a, e + combining acute, b
    try testing.expectEqual(@as(usize, 1), nextBoundary(line, 0));
    try testing.expectEqual(@as(usize, 4), nextBoundary(line, 1));
    try testing.expectEqual(@as(usize, 1), prevBoundary(line, 4));
    try testing.expectEqual(@as(usize, 2), columnOf(line, 4, .unicode));
}

test "wide characters take two columns" {
    const line = "a漢b";
    try testing.expectEqual(@as(usize, 3), columnOf(line, 4, .unicode));
    try testing.expectEqual(@as(usize, 1), indexAtColumn(line, 2, .unicode));
    try testing.expectEqual(@as(usize, 4), indexAtColumn(line, 3, .unicode));
}

test "an emoji with a modifier is one unit" {
    const line = "👍🏽x";
    try testing.expectEqual(@as(usize, 8), nextBoundary(line, 0));
    try testing.expectEqual(@as(usize, 2), columnOf(line, 8, .unicode));
}

test "tabs extend to the next tab stop" {
    try testing.expectEqual(@as(usize, 4), columnOf("\tx", 1, .unicode));
    try testing.expectEqual(@as(usize, 4), columnOf("ab\tx", 3, .unicode));
    try testing.expectEqual(@as(usize, 0), indexAtColumn("\tx", 2, .unicode));
    try testing.expectEqual(@as(usize, 1), indexAtColumn("\tx", 4, .unicode));
}

test "control characters and invalid bytes are single units" {
    const line = "a\rb\xffc";
    var units = UnitIterator.init(line);
    const kinds = [_]Unit.Kind{ .grapheme, .control, .grapheme, .invalid, .grapheme };
    for (kinds) |kind| try testing.expectEqual(kind, units.next().?.kind);
    try testing.expectEqual(@as(?Unit, null), units.next());
    try testing.expectEqual(@as(usize, 1 + 2 + 1 + 4), columnOf(line, 4, .unicode));
    try testing.expectEqualStrings("^M", controlText('\r'));
    try testing.expectEqualStrings("<FF>", invalidText(0xff));
}

test "sanitize escapes terminal control sequences" {
    const escaped = try sanitize(testing.allocator, "a\x1b[2Jb\xff");
    defer testing.allocator.free(escaped);
    try testing.expectEqualStrings("a^[[2Jb<FF>", escaped);
}

test "columns past the end clamp to the line length" {
    try testing.expectEqual(@as(usize, 3), indexAtColumn("abc", 99, .unicode));
}
