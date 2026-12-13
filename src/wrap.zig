//! Text that does not fit a dialog's width: vaxis wraps it at word
//! boundaries (`Window.print` with `.word`), and `rows` measures that
//! wrapping without drawing, so a dialog can size itself first. Buttons
//! are laid out in rows too, each kept whole.

const std = @import("std");
const vaxis = @import("vaxis");

/// The rows `segments` take when wrapped at word boundaries in `width`
/// columns of `win`'s screen; at least one.
pub fn rows(win: vaxis.Window, segments: []const vaxis.Segment, width: u16) u16 {
    if (width == 0) return 1;
    var measure = win;
    measure.width = width;
    measure.height = std.math.maxInt(u16);
    const result = measure.print(segments, .{ .wrap = .word, .commit = false });
    return @max(1, result.row + @intFromBool(result.col > 0));
}

/// The rows one segment of `text` takes; see `rows`.
pub fn textRows(win: vaxis.Window, text: []const u8, width: u16) u16 {
    return rows(win, &.{.{ .text = text }}, width);
}

/// Prints `segments` in `win`, wrapped at word boundaries.
pub fn print(win: vaxis.Window, segments: []const vaxis.Segment) vaxis.Window.PrintResult {
    return win.print(segments, .{ .wrap = .word });
}

/// Prints one segment; see `print`.
pub fn printText(win: vaxis.Window, text: []const u8, style: vaxis.Style) vaxis.Window.PrintResult {
    return print(win, &.{.{ .text = text, .style = style }});
}

pub const Place = struct { col: u16, row: u16 };

/// Places buttons `widths` wide left to right, `gap` columns apart, in
/// rows of `width` columns; a button that does not fit starts the next
/// row. With `right`, each row is pushed to the right edge, as in a
/// QDialogButtonBox. Returns the rows used.
pub fn placeButtons(places: []Place, widths: []const u16, width: u16, gap: u16, right: bool) u16 {
    std.debug.assert(places.len == widths.len);
    var row: u16 = 0;
    var col: u16 = 0;
    var row_start: usize = 0;
    for (widths, 0..) |button_width, i| {
        if (i > row_start and col + gap + button_width > width) {
            if (right) shiftRow(places[row_start..i], width -| col);
            row += 1;
            col = 0;
            row_start = i;
        }
        if (i > row_start) col += gap;
        places[i] = .{ .col = col, .row = row };
        col += button_width;
    }
    if (right) shiftRow(places[row_start..], width -| col);
    return if (widths.len == 0) 0 else row + 1;
}

fn shiftRow(places: []Place, by: u16) void {
    for (places) |*place| place.col += by;
}

test placeButtons {
    var places: [5]Place = undefined;
    // "[S]top   Keep [B]oth ..." in 30 columns.
    const widths = [_]u16{ 6, 11, 15, 9, 13 };
    try std.testing.expectEqual(@as(u16, 3), placeButtons(&places, &widths, 30, 3, false));
    try std.testing.expectEqualSlices(Place, &.{
        .{ .col = 0, .row = 0 }, .{ .col = 9, .row = 0 }, .{ .col = 0, .row = 1 }, .{ .col = 18, .row = 1 }, .{ .col = 0, .row = 2 },
    }, &places);
    try std.testing.expectEqual(@as(u16, 3), placeButtons(&places, &widths, 30, 3, true));
    try std.testing.expectEqual(Place{ .col = 10, .row = 0 }, places[0]);
    try std.testing.expectEqual(Place{ .col = 17, .row = 2 }, places[4]);
    // A button wider than the row gets a row of its own.
    var one: [2]Place = undefined;
    try std.testing.expectEqual(@as(u16, 2), placeButtons(&one, &.{ 4, 40 }, 30, 1, false));
    try std.testing.expectEqual(Place{ .col = 0, .row = 1 }, one[1]);
}

test rows {
    var screen = try vaxis.Screen.init(std.testing.allocator, .{ .rows = 5, .cols = 20, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(std.testing.allocator);
    const win: vaxis.Window = .{ .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0, .width = 20, .height = 5, .screen = &screen };
    try std.testing.expectEqual(@as(u16, 1), textRows(win, "", 10));
    try std.testing.expectEqual(@as(u16, 1), textRows(win, "0123456789", 10));
    try std.testing.expectEqual(@as(u16, 2), textRows(win, "Auto reload or close", 12));
    // Taller than the window it measures in.
    try std.testing.expectEqual(@as(u16, 8), textRows(win, "a b c d e f g h", 1));
    // A word longer than the width breaks inside it.
    try std.testing.expectEqual(@as(u16, 3), textRows(win, "/home/user/projects", 8));
}
