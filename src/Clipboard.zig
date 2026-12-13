//! Text copied or cut in zedit, shared by the panels. Every copy is also
//! offered to the terminal's clipboard: main.zig writes it with OSC 52 when
//! `system_pending` is set. Terminals that ignore OSC 52 keep only this copy.

const std = @import("std");
const Rope = @import("Rope.zig");
const Allocator = std.mem.Allocator;

const Clipboard = @This();

allocator: Allocator,
text: std.ArrayList(u8) = .empty,
system_pending: bool = false,

pub fn init(allocator: Allocator) Clipboard {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Clipboard) void {
    self.text.deinit(self.allocator);
    self.* = undefined;
}

/// Replaces the contents with bytes `start..end` of `rope`.
pub fn setFromRope(self: *Clipboard, rope: Rope, start: usize, end: usize) Allocator.Error!void {
    self.text.clearRetainingCapacity();
    try rope.appendRange(self.allocator, start, end, &self.text);
    self.system_pending = true;
}

pub fn setText(self: *Clipboard, text: []const u8) Allocator.Error!void {
    self.text.clearRetainingCapacity();
    try self.text.appendSlice(self.allocator, text);
    self.system_pending = true;
}
