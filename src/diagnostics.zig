//! Turning raw process output into lines for the output panel, and finding
//! source locations in compiler messages.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Severity = enum { err, warning, note };

pub const Location = struct {
    /// As printed: relative to the compiler's working directory, or absolute.
    path: []const u8,
    /// 1-based.
    line: usize,
    /// 1-based byte column.
    column: usize,
    severity: Severity,
};

/// Parses "path:line:column: error: message", the format used by Zig and by
/// Clang (`zig cc`). The path may itself contain colons (e.g. "C:\x.zig").
pub fn parseLocation(line: []const u8) ?Location {
    const markers = [_]struct { text: []const u8, severity: Severity }{
        .{ .text = ": error:", .severity = .err },
        .{ .text = ": warning:", .severity = .warning },
        .{ .text = ": note:", .severity = .note },
    };
    for (markers) |marker| {
        const at = std.mem.indexOf(u8, line, marker.text) orelse continue;
        const after = at + marker.text.len;
        if (after < line.len and line[after] != ' ') continue;
        if (parsePosition(line[0..at])) |position| {
            return .{
                .path = position.path,
                .line = position.line,
                .column = position.column,
                .severity = marker.severity,
            };
        }
    }
    return null;
}

/// Splits "path:line:column" from the right.
fn parsePosition(text: []const u8) ?struct { path: []const u8, line: usize, column: usize } {
    const column_colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return null;
    const line_colon = std.mem.lastIndexOfScalar(u8, text[0..column_colon], ':') orelse return null;
    const path = text[0..line_colon];
    if (path.len == 0) return null;
    const line = std.fmt.parseInt(usize, text[line_colon + 1 .. column_colon], 10) catch return null;
    const column = std.fmt.parseInt(usize, text[column_colon + 1 ..], 10) catch return null;
    if (line == 0) return null;
    return .{ .path = path, .line = line, .column = @max(column, 1) };
}

/// What a terminal would show for one line of output: a carriage return
/// returns to the start of the line, so only the text after the last one
/// remains; ANSI escape sequences (colors, cursor movement) are removed.
pub fn cleanOutputLine(allocator: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var line = raw;
    if (std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
    if (std.mem.lastIndexOfScalar(u8, line, '\r')) |cr| line = line[cr + 1 ..];
    return stripEscapeSequences(allocator, line);
}

fn stripEscapeSequences(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(allocator, text.len);
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != 0x1b) {
            out.appendAssumeCapacity(text[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= text.len) break;
        switch (text[i]) {
            // CSI: ESC [ parameters, intermediates, final byte 0x40..0x7e.
            '[' => {
                i += 1;
                while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) i += 1;
                i += 1;
            },
            // OSC: ESC ] ... terminated by BEL or ESC \.
            ']' => {
                i += 1;
                while (i < text.len) : (i += 1) {
                    if (text[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
            },
            // Any other two-byte escape.
            else => i += 1,
        }
    }
    return out.toOwnedSlice(allocator);
}

const testing = std.testing;

test "parses Zig error locations" {
    const location = parseLocation("src/main.zig:7:11: error: unused local constant").?;
    try testing.expectEqualStrings("src/main.zig", location.path);
    try testing.expectEqual(@as(usize, 7), location.line);
    try testing.expectEqual(@as(usize, 11), location.column);
    try testing.expectEqual(Severity.err, location.severity);
}

test "parses notes, warnings and Windows paths" {
    try testing.expectEqual(Severity.note, parseLocation("/a/b.zig:1:2: note: here").?.severity);
    const w = parseLocation("C:\\src\\x.c:3:5: warning: unused variable").?;
    try testing.expectEqualStrings("C:\\src\\x.c", w.path);
    try testing.expectEqual(Severity.warning, w.severity);
}

test "ignores lines that are not locations" {
    try testing.expectEqual(@as(?Location, null), parseLocation("error: 1 compilation errors"));
    try testing.expectEqual(@as(?Location, null), parseLocation("    const unused: u32 = 5;"));
    try testing.expectEqual(@as(?Location, null), parseLocation("x:y:z: error: nope"));
    try testing.expectEqual(@as(?Location, null), parseLocation("a.zig:1:2: errors: nope"));
}

test "cleans escape sequences and carriage returns" {
    const cleaned = try cleanOutputLine(testing.allocator, "50%\r100% \x1b[31mdone\x1b[0m \x1b]0;title\x07!\r");
    defer testing.allocator.free(cleaned);
    try testing.expectEqualStrings("100% done !", cleaned);
}
