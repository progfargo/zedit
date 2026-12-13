//! A pulled-down menu's box, shared by the menu bar and the context menus:
//! a bordered list of items with a check mark column, the label, and the
//! shortcut or a submenu arrow on the right.

const std = @import("std");
const vaxis = @import("vaxis");
const Theme = @import("theme.zig").Theme;
const mouse = @import("mouse.zig");

pub const Row = struct {
    label: []const u8 = "",
    /// The shortcut, or "▸" for a submenu.
    right: []const u8 = "",
    enabled: bool = true,
    checked: bool = false,
    separator: bool = false,
};

pub fn width(rows: []const Row) u16 {
    var labels: usize = 0;
    var rights: usize = 0;
    for (rows) |row| {
        if (row.separator) continue;
        labels = @max(labels, vaxis.gwidth.gwidth(row.label, .unicode));
        rights = @max(rights, vaxis.gwidth.gwidth(row.right, .unicode));
    }
    // Border, check mark column, label, gap, shortcut, margin, border.
    const gap: usize = if (rights > 0) 3 else 0;
    return @intCast(1 + 2 + labels + gap + rights + 1 + 1);
}

/// Draws the box with its top left corner at (`x_wanted`, `y_wanted`) in
/// `screen`, moved to fit. Returns where it was drawn, in screen cells.
pub fn draw(screen: vaxis.Window, rows: []const Row, x_wanted: i32, y_wanted: i32, selected: ?usize, focused: bool, theme: Theme) mouse.Rect {
    const box_width = width(rows);
    const height: u16 = @intCast(rows.len + 2);
    var x = x_wanted;
    if (x + box_width > screen.width) x = @as(i32, screen.width) - box_width;
    if (x < 0) x = 0;
    var y = y_wanted;
    if (y + height > screen.height) y = @as(i32, screen.height) - height;
    if (y < 0) y = 0;

    const outer = screen.child(.{ .x_off = @intCast(x), .y_off = @intCast(y), .width = box_width, .height = height });
    outer.fill(.{ .style = theme.menu });
    const inner = screen.child(.{
        .x_off = @intCast(x),
        .y_off = @intCast(y),
        .width = box_width,
        .height = height,
        .border = .{ .where = .all, .style = theme.menu },
    });
    for (rows, 0..) |row, i| {
        const r: u16 = @intCast(i);
        if (row.separator) {
            var col: u16 = 0;
            while (col < box_width) : (col += 1) {
                const grapheme = if (col == 0) "├" else if (col == box_width - 1) "┤" else "─";
                outer.writeCell(col, r + 1, .{ .char = .{ .grapheme = grapheme, .width = 1 }, .style = theme.menu });
            }
            continue;
        }
        var style = if (!row.enabled) theme.menu_disabled else theme.menu;
        if (selected == i and row.enabled) {
            style = if (focused) theme.menu_selected else theme.menu_open;
            inner.child(.{ .y_off = r, .height = 1 }).fill(.{ .style = style });
        }
        if (row.checked) _ = inner.printSegment(.{ .text = "✓", .style = style }, .{ .row_offset = r, .wrap = .none });
        _ = inner.printSegment(.{ .text = row.label, .style = style }, .{ .row_offset = r, .col_offset = 2, .wrap = .none });
        const right_width: u16 = @intCast(vaxis.gwidth.gwidth(row.right, .unicode));
        _ = inner.printSegment(.{ .text = row.right, .style = style }, .{
            .row_offset = r,
            .col_offset = inner.width -| right_width -| 1,
            .wrap = .none,
        });
    }
    return .{ .x = outer.x_off, .y = outer.y_off, .width = box_width, .height = height };
}

/// The row under the event in a box drawn at `rect`, if any.
pub fn rowAt(rect: mouse.Rect, e: mouse.Event) ?usize {
    if (!e.in(rect)) return null;
    const y = e.y(rect);
    if (y < 1 or y >= rect.height - 1) return null;
    return @intCast(y - 1);
}
