//! Mouse events as the panels see them, and the screen areas they were
//! drawn in. Panels remember where they drew their parts (`Rect`, `Hits`)
//! so a click can be mapped back to what is under it.

const std = @import("std");
const vaxis = @import("vaxis");

/// An area of the screen, in cells.
pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: u16 = 0,
    height: u16 = 0,

    pub fn of(win: vaxis.Window) Rect {
        return .{ .x = win.x_off, .y = win.y_off, .width = win.width, .height = win.height };
    }

    pub fn contains(r: Rect, col: i32, row: i32) bool {
        return col >= r.x and col < r.x + r.width and row >= r.y and row < r.y + r.height;
    }
};

pub const Button = enum { left, middle, right, wheel_up, wheel_down, wheel_left, wheel_right, back, forward, none };

pub const Kind = enum {
    press,
    release,
    /// Moved with a button held.
    drag,
    /// Moved with no button held.
    motion,
};

pub const Event = struct {
    /// The screen cell.
    col: i32,
    row: i32,
    button: Button,
    kind: Kind,
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    /// For a press: 1, 2 for a double click, 3 for a triple click.
    clicks: u8 = 1,

    pub fn from(m: vaxis.Mouse) Event {
        return .{
            .col = m.col,
            .row = m.row,
            .button = switch (m.button) {
                .left => .left,
                .middle => .middle,
                .right => .right,
                .wheel_up => .wheel_up,
                .wheel_down => .wheel_down,
                .wheel_left => .wheel_left,
                .wheel_right => .wheel_right,
                .button_8 => .back,
                .button_9 => .forward,
                else => .none,
            },
            .kind = switch (m.type) {
                .press => .press,
                .release => .release,
                .drag => .drag,
                .motion => .motion,
            },
            .shift = m.mods.shift,
            .alt = m.mods.alt,
            .ctrl = m.mods.ctrl,
        };
    }

    pub fn in(e: Event, r: Rect) bool {
        return r.contains(e.col, e.row);
    }

    /// The column relative to `r`'s left edge; negative to its left.
    pub fn x(e: Event, r: Rect) i32 {
        return e.col - r.x;
    }

    /// The row relative to `r`'s top edge; negative above it.
    pub fn y(e: Event, r: Rect) i32 {
        return e.row - r.y;
    }

    pub fn isPress(e: Event, button: Button) bool {
        return e.kind == .press and e.button == button;
    }

    pub fn isWheel(e: Event) bool {
        return e.kind == .press and switch (e.button) {
            .wheel_up, .wheel_down, .wheel_left, .wheel_right => true,
            else => false,
        };
    }

    /// Lines a wheel step scrolls: negative up, positive down.
    pub fn wheelLines(e: Event) isize {
        return switch (e.button) {
            .wheel_up => -wheel_lines,
            .wheel_down => wheel_lines,
            else => 0,
        };
    }
};

/// QApplication::wheelScrollLines.
pub const wheel_lines = 3;

/// QApplication::doubleClickInterval.
pub const double_click_ms = 400;

/// The parts of a panel that react to clicks, recorded while drawing.
pub fn Hits(comptime Id: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        rects: [capacity]Rect = undefined,
        ids: [capacity]Id = undefined,
        len: usize = 0,

        pub fn clear(self: *Self) void {
            self.len = 0;
        }

        pub fn add(self: *Self, rect: Rect, id: Id) void {
            if (self.len == capacity) return;
            self.rects[self.len] = rect;
            self.ids[self.len] = id;
            self.len += 1;
        }

        /// The part under the cell; the one drawn last wins.
        pub fn find(self: Self, col: i32, row: i32) ?Id {
            var i = self.len;
            while (i > 0) {
                i -= 1;
                if (self.rects[i].contains(col, row)) return self.ids[i];
            }
            return null;
        }

        pub fn at(self: Self, e: Event) ?Id {
            return self.find(e.col, e.row);
        }
    };
}

test "hits find the part under a cell" {
    var hits: Hits(u8, 4) = .{};
    hits.add(.{ .x = 0, .y = 0, .width = 10, .height = 1 }, 1);
    hits.add(.{ .x = 2, .y = 0, .width = 3, .height = 1 }, 2);
    try std.testing.expectEqual(2, hits.find(3, 0));
    try std.testing.expectEqual(1, hits.find(9, 0));
    try std.testing.expectEqual(null, hits.find(10, 0));
    try std.testing.expectEqual(null, hits.find(0, 1));
}
