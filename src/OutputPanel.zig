//! Message area at the bottom of the screen. Will also hold build output.

const std = @import("std");
const vaxis = @import("vaxis");
const Theme = @import("theme.zig").Theme;
const text_layout = @import("text_layout.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const OutputPanel = @This();

const max_messages = 500;

allocator: Allocator,
messages: std.ArrayList(Message) = .empty,
/// Lines scrolled up from the newest message; 0 follows new messages.
scroll_back: usize = 0,

pub const Kind = enum { info, success, warning, err };

const Message = struct {
    kind: Kind,
    /// Already sanitized for the terminal.
    text: []u8,
};

pub fn init(allocator: Allocator) OutputPanel {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *OutputPanel) void {
    for (self.messages.items) |message| self.allocator.free(message.text);
    self.messages.deinit(self.allocator);
    self.* = undefined;
}

/// Adds a formatted message. Out of memory drops the message rather than
/// failing the operation being reported.
pub fn print(self: *OutputPanel, kind: Kind, comptime format: []const u8, args: anytype) void {
    const raw = std.fmt.allocPrint(self.allocator, format, args) catch return;
    defer self.allocator.free(raw);
    const text = text_layout.sanitize(self.allocator, raw) catch return;

    self.messages.append(self.allocator, .{ .kind = kind, .text = text }) catch {
        self.allocator.free(text);
        return;
    };
    if (self.messages.items.len > max_messages) {
        const oldest = self.messages.orderedRemove(0);
        self.allocator.free(oldest.text);
    }
}

pub fn handleKey(self: *OutputPanel, key: Key) void {
    const count = self.messages.items.len;
    if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{})) {
        if (self.scroll_back + 1 < count) self.scroll_back += 1;
    } else if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{})) {
        self.scroll_back -|= 1;
    } else if (key.matchesAny(&.{ Key.home, Key.kp_home }, .{})) {
        self.scroll_back = count -| 1;
    } else if (key.matchesAny(&.{ Key.end, Key.kp_end }, .{})) {
        self.scroll_back = 0;
    }
}

pub fn draw(self: *OutputPanel, win: vaxis.Window, theme: Theme) void {
    if (win.height == 0) return;
    const last = self.messages.items.len -| self.scroll_back;
    const first = last -| win.height;

    for (self.messages.items[first..last], 0..) |message, i| {
        const style = switch (message.kind) {
            .info => theme.message_info,
            .success => theme.message_success,
            .warning => theme.message_warning,
            .err => theme.message_error,
        };
        _ = win.printSegment(.{ .text = message.text, .style = style }, .{
            .row_offset = @intCast(i),
            .wrap = .none,
        });
    }
}
