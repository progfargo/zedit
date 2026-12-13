//! LiteIDE's Quick Open popup with its "Go to Line" filter (Ctrl+L):
//! the input starts with the filter's symbol ':' and a line number follows
//! it. The list shows one hint (QuickOpenLines::update); Enter goes to the
//! line if it is valid and leaves the popup open otherwise; Escape closes
//! it. LiteIDE switches to its file filter when the input does not start
//! with ':'; zedit has no file filter yet and says so.

const std = @import("std");
const vaxis = @import("vaxis");
const LineEdit = @import("LineEdit.zig");
const Clipboard = @import("Clipboard.zig");
const Theme = @import("theme.zig").Theme;
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const QuickOpen = @This();

const symbol = ":";

allocator: Allocator,
visible: bool = false,
input: LineEdit,
/// The list's single row.
item: std.ArrayList(u8) = .empty,
/// Lines of the current file, for the hint and the range check.
line_count: usize = 1,

pub const Action = union(enum) {
    none,
    close,
    /// A 1-based line number.
    go_to_line: usize,
};

pub fn init(allocator: Allocator) QuickOpen {
    return .{ .allocator = allocator, .input = .init(allocator) };
}

pub fn deinit(self: *QuickOpen) void {
    self.input.deinit();
    self.item.deinit(self.allocator);
    self.* = undefined;
}

pub fn setClipboard(self: *QuickOpen, clipboard: *Clipboard) void {
    self.input.clipboard = clipboard;
}

/// QuickOpenManager::showPopup with the line filter.
pub fn showLines(self: *QuickOpen, line_count: usize) !void {
    self.visible = true;
    self.line_count = line_count;
    _ = try self.input.setText(symbol);
    try self.update();
}

pub fn hide(self: *QuickOpen) void {
    self.visible = false;
}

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
    if (!std.mem.startsWith(u8, text, symbol)) return null;
    const line = parseLine(text[symbol.len..]) orelse return null;
    if (line <= 0 or line > self.line_count) return null;
    return @intCast(line);
}

/// QuickOpenLines::update.
fn update(self: *QuickOpen) !void {
    self.item.clearRetainingCapacity();
    if (!std.mem.startsWith(u8, self.input.value(), symbol)) {
        try self.item.appendSlice(self.allocator, "Opening files is not supported yet; type ':' and a line number");
    } else if (self.validLine()) |line| {
        try self.item.print(self.allocator, "Go to Line {d}", .{line});
    } else {
        try self.item.print(self.allocator, "Type a line number between 1 and {d} to navigate to", .{self.line_count});
    }
}

pub fn paste(self: *QuickOpen, text: []const u8) !void {
    if (try self.input.insert(text) == .changed) try self.update();
}

pub fn handleKey(self: *QuickOpen, key: Key) !Action {
    if (key.matches(Key.escape, .{})) return .close;
    if (key.codepoint == Key.enter or key.codepoint == Key.kp_enter) {
        const line = self.validLine() orelse return .none;
        return .{ .go_to_line = line };
    }
    if (try self.input.handleKey(key) == .changed) try self.update();
    return .none;
}

/// Draws the popup at the top of `area`, centered.
pub fn draw(self: *QuickOpen, area: vaxis.Window, theme: Theme) void {
    const width: u16 = @min(area.width, @max(@as(u16, 40), @min(area.width -| 4, 72)));
    if (width < 8 or area.height < 4) return;
    const box = area.child(.{
        .x_off = @intCast((area.width - width) / 2),
        .y_off = 0,
        .width = width,
        .height = 4,
        .border = .{ .where = .all, .style = theme.border_focused },
    });
    box.clear();
    self.input.draw(box.child(.{ .height = 1 }), theme, true);
    const row = box.child(.{ .y_off = 1, .height = 1 });
    row.fill(.{ .style = theme.selected });
    _ = row.printSegment(.{ .text = self.item.items, .style = theme.selected }, .{ .wrap = .none });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn typeText(q: *QuickOpen, text: []const u8) !void {
    for (text) |*c| _ = try q.handleKey(.{ .codepoint = c.*, .text = c[0..1] });
}

test "go to line follows QuickOpenLines" {
    var q: QuickOpen = .init(testing.allocator);
    defer q.deinit();
    try q.showLines(120);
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
