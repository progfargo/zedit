//! The file name popup zedit uses where LiteIDE shows a dialog: New File
//! (NewFileDialog's name and location in one path) and Save As
//! (QFileDialog::getSaveFileName). Enter accepts, Escape cancels; a problem
//! with the path is shown under the input and the popup stays open.

const std = @import("std");
const vaxis = @import("vaxis");
const LineEdit = @import("LineEdit.zig");
const Clipboard = @import("Clipboard.zig");
const Theme = @import("theme.zig").Theme;
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const PathPrompt = @This();

allocator: Allocator,
visible: bool = false,
title: []const u8 = "",
input: LineEdit,
/// Shown under the input; empty for the hint.
message: std.ArrayList(u8) = .empty,

pub const Action = enum { none, cancel, accept };

pub fn init(allocator: Allocator) PathPrompt {
    return .{ .allocator = allocator, .input = .init(allocator) };
}

pub fn deinit(self: *PathPrompt) void {
    self.input.deinit();
    self.message.deinit(self.allocator);
    self.* = undefined;
}

pub fn setClipboard(self: *PathPrompt, clipboard: *Clipboard) void {
    self.input.clipboard = clipboard;
}

/// `title` must outlive the popup.
pub fn show(self: *PathPrompt, title: []const u8, initial: []const u8) !void {
    self.visible = true;
    self.title = title;
    self.message.clearRetainingCapacity();
    _ = try self.input.setText(initial);
}

pub fn hide(self: *PathPrompt) void {
    self.visible = false;
}

/// The path as entered, without surrounding whitespace (as LiteIDE trims).
pub fn path(self: PathPrompt) []const u8 {
    return std.mem.trim(u8, self.input.value(), " \t");
}

pub fn fail(self: *PathPrompt, comptime format: []const u8, args: anytype) void {
    self.message.clearRetainingCapacity();
    self.message.print(self.allocator, format, args) catch {};
}

pub fn paste(self: *PathPrompt, text: []const u8) !void {
    _ = try self.input.insert(text);
}

pub fn handleKey(self: *PathPrompt, key: Key) !Action {
    if (key.matches(Key.escape, .{})) return .cancel;
    if (key.codepoint == Key.enter or key.codepoint == Key.kp_enter) {
        if (self.path().len == 0) return .none;
        return .accept;
    }
    if (try self.input.handleKey(key) == .changed) self.message.clearRetainingCapacity();
    return .none;
}

/// Draws the popup in the middle of `area`.
pub fn draw(self: *PathPrompt, area: vaxis.Window, theme: Theme) void {
    const width: u16 = @min(area.width, @max(@as(u16, 40), @min(area.width -| 4, 72)));
    if (width < 8 or area.height < 4) return;
    const y: u16 = (area.height - 4) / 2;
    const box = area.child(.{
        .x_off = @intCast((area.width - width) / 2),
        .y_off = y,
        .width = width,
        .height = 4,
        .border = .{ .where = .all, .style = theme.border_focused },
    });
    box.clear();
    const top = area.child(.{ .x_off = @intCast((area.width - width) / 2 + 2), .y_off = y, .width = width -| 4, .height = 1 });
    _ = top.printSegment(.{ .text = self.title, .style = theme.border_focused }, .{ .wrap = .none });
    self.input.draw(box.child(.{ .height = 1 }), theme, true);
    const row = box.child(.{ .y_off = 1, .height = 1 });
    if (self.message.items.len > 0) {
        _ = row.printSegment(.{ .text = self.message.items, .style = theme.message_error }, .{ .wrap = .none });
    } else {
        _ = row.printSegment(.{ .text = "Enter to accept, Escape to cancel", .style = theme.line_number }, .{ .wrap = .none });
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "path prompt trims, refuses empty input and clears errors on edit" {
    var prompt: PathPrompt = .init(testing.allocator);
    defer prompt.deinit();
    try prompt.show(" Save As ", "  ");
    try testing.expectEqual(Action.none, try prompt.handleKey(.{ .codepoint = Key.enter }));
    _ = try prompt.input.setText(" src/a.zig ");
    try testing.expectEqualStrings("src/a.zig", prompt.path());
    try testing.expectEqual(Action.accept, try prompt.handleKey(.{ .codepoint = Key.enter }));
    prompt.fail("{s} exists", .{"x"});
    try testing.expectEqualStrings("x exists", prompt.message.items);
    _ = try prompt.handleKey(.{ .codepoint = 'b', .text = "b" });
    try testing.expectEqualStrings("", prompt.message.items);
    try testing.expectEqual(Action.cancel, try prompt.handleKey(.{ .codepoint = Key.escape }));
}
