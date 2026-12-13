//! Text from language servers made fit for a tooltip, as LiteIDE's gopls
//! plugin does it (markupText, goplsMarkdownToText) and as its editor cuts
//! long tooltips (simpleInfo).

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;

/// GoplsPlugin::markupText: a MarkedString, MarkupContent or an array of
/// them, as plain text. Owned.
pub fn markupText(allocator: Allocator, value: json.Value) Allocator.Error![]u8 {
    switch (value) {
        .string => |text| return markdownToText(allocator, text),
        .object => |object| {
            const text = if (object.get("value")) |v| (if (v == .string) v.string else "") else "";
            const kind = if (object.get("kind")) |k| (if (k == .string) k.string else "") else "";
            if (std.mem.eql(u8, kind, "markdown")) return markdownToText(allocator, text);
            const unescaped = try unescapeNewlines(allocator, text);
            defer allocator.free(unescaped);
            return allocator.dupe(u8, trimQt(unescaped));
        },
        .array => |array| {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            for (array.items) |part| {
                const text = try markupText(allocator, part);
                defer allocator.free(text);
                if (text.len == 0) continue;
                if (out.items.len > 0) try out.appendSlice(allocator, "\n\n");
                try out.appendSlice(allocator, text);
            }
            return out.toOwnedSlice(allocator);
        },
        else => return allocator.dupe(u8, ""),
    }
}

/// QString::trimmed: ASCII and Unicode spaces at both ends; the ASCII ones
/// are what servers send.
fn trimQt(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\n\r\x0b\x0c");
}

/// Escaped "\n" and "\r" become real ones.
fn unescapeNewlines(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    const a = try std.mem.replaceOwned(u8, allocator, text, "\\n", "\n");
    defer allocator.free(a);
    return std.mem.replaceOwned(u8, allocator, a, "\\r", "\r");
}

/// goplsMarkdownToText.
pub fn markdownToText(allocator: Allocator, markdown: []const u8) Allocator.Error![]u8 {
    const text = try unescapeNewlines(allocator, markdown);
    defer allocator.free(text);

    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);
    var line_buffer: std.ArrayList(u8) = .empty;
    defer line_buffer.deinit(allocator);
    var in_code_block = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |raw| {
        const trimmed = trimQt(raw);
        if (std.mem.startsWith(u8, trimmed, "```")) {
            in_code_block = !in_code_block;
            continue;
        }
        line_buffer.clearRetainingCapacity();
        try line_buffer.appendSlice(allocator, raw);
        if (!in_code_block) {
            if (isPackageDocLink(raw)) continue;
            if (std.mem.eql(u8, trimmed, "---") or std.mem.eql(u8, trimmed, "***") or std.mem.eql(u8, trimmed, "___")) {
                line_buffer.clearRetainingCapacity();
            }
            try replaceLinks(allocator, &line_buffer);
            try removeAll(&line_buffer, "**");
            try removeAll(&line_buffer, "__");
            try removeAll(&line_buffer, "`");
            removeBullet(&line_buffer);
            // Keep tooltip lines readable without changing code blocks.
            while (utf16Length(line_buffer.items) > 90) {
                const break_at = lastSpaceAtOrBefore(line_buffer.items, 90) orelse break;
                if (break_at == 0) break;
                if (!first) try result.append(allocator, '\n');
                first = false;
                try result.appendSlice(allocator, line_buffer.items[0..break_at]);
                const rest = line_buffer.items.len - (break_at + 1);
                std.mem.copyForwards(u8, line_buffer.items[0..rest], line_buffer.items[break_at + 1 ..]);
                line_buffer.shrinkRetainingCapacity(rest);
            }
        }
        if (!first) try result.append(allocator, '\n');
        first = false;
        try result.appendSlice(allocator, line_buffer.items);
    }
    // Runs of blank lines become one.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (result.items) |c| {
        if (c == '\n' and std.mem.endsWith(u8, out.items, "\n\n")) continue;
        try out.append(allocator, c);
    }
    const trimmed = trimQt(out.items);
    const owned = try allocator.dupe(u8, trimmed);
    out.deinit(allocator);
    return owned;
}

/// "^\s*\[.* on pkg\.go\.dev\]\([^\)]*\)\s*$".
fn isPackageDocLink(line: []const u8) bool {
    const text = trimQt(line);
    if (text.len == 0 or text[0] != '[' or text[text.len - 1] != ')') return false;
    const open = std.mem.lastIndexOf(u8, text, "](") orelse return false;
    if (!std.mem.endsWith(u8, text[0..open], " on pkg.go.dev")) return false;
    return std.mem.indexOfScalar(u8, text[open + 2 .. text.len - 1], ')') == null;
}

/// "\[([^\]]+)\]\([^\)]*\)" replaced by the text in brackets, repeatedly
/// from the start, as the while loop over QRegExp::indexIn does.
fn replaceLinks(allocator: Allocator, line: *std.ArrayList(u8)) Allocator.Error!void {
    while (findLink(line.items)) |link| {
        const label = try allocator.dupe(u8, line.items[link.label_start..link.label_end]);
        defer allocator.free(label);
        try line.replaceRange(allocator, link.start, link.end - link.start, label);
    }
}

const Link = struct { start: usize, end: usize, label_start: usize, label_end: usize };

fn findLink(text: []const u8) ?Link {
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, start, '[')) |open| : (start = open + 1) {
        const close = std.mem.indexOfScalarPos(u8, text, open + 1, ']') orelse return null;
        if (close == open + 1) continue;
        if (close + 1 >= text.len or text[close + 1] != '(') continue;
        const paren = std.mem.indexOfScalarPos(u8, text, close + 2, ')') orelse continue;
        return .{ .start = open, .end = paren + 1, .label_start = open + 1, .label_end = close };
    }
    return null;
}

fn removeAll(line: *std.ArrayList(u8), needle: []const u8) Allocator.Error!void {
    var kept: usize = 0;
    var i: usize = 0;
    const items = line.items;
    while (i < items.len) {
        if (std.mem.startsWith(u8, items[i..], needle)) {
            i += needle.len;
            continue;
        }
        items[kept] = items[i];
        kept += 1;
        i += 1;
    }
    line.shrinkRetainingCapacity(kept);
}

/// "^\s*[-*+]\s+" removed.
fn removeBullet(line: *std.ArrayList(u8)) void {
    const items = line.items;
    var i: usize = 0;
    while (i < items.len and isSpace(items[i])) i += 1;
    if (i >= items.len or std.mem.indexOfScalar(u8, "-*+", items[i]) == null) return;
    var j = i + 1;
    if (j >= items.len or !isSpace(items[j])) return;
    while (j < items.len and isSpace(items[j])) j += 1;
    const rest = items.len - j;
    std.mem.copyForwards(u8, items[0..rest], items[j..]);
    line.shrinkRetainingCapacity(rest);
}

fn isSpace(c: u8) bool {
    return std.mem.indexOfScalar(u8, " \t\n\r\x0b\x0c", c) != null;
}

/// QString::size: UTF-16 code units.
fn utf16Length(text: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        count += if (len == 4) 2 else 1;
        i += @min(len, text.len - i);
    }
    return count;
}

/// QString::lastIndexOf(' ', from): the byte index of the last space at
/// UTF-16 index `from` or before.
fn lastSpaceAtOrBefore(text: []const u8, from: usize) ?usize {
    var found: ?usize = null;
    var units: usize = 0;
    var i: usize = 0;
    while (i < text.len and units <= from) {
        if (text[i] == ' ') found = i;
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        units += if (len == 4) 2 else 1;
        i += @min(len, text.len - i);
    }
    return found;
}

/// LiteEditorWidgetBase's simpleInfo without keepLastLine: past
/// `max_lines` lines the text is cut, trailing blank lines dropped, and
/// "..." added. Returns a slice of `text` or a string in `arena`.
pub fn simpleInfo(arena: Allocator, text: []const u8, max_lines: usize) Allocator.Error![]const u8 {
    var count: usize = 1;
    var cut: ?usize = null;
    for (text, 0..) |c, i| {
        if (c != '\n') continue;
        if (count == max_lines) cut = cut orelse i;
        count += 1;
    }
    if (count <= max_lines) return text;
    var kept = text[0..cut.?];
    while (kept.len > 0) {
        const last_start = if (std.mem.lastIndexOfScalar(u8, kept, '\n')) |n| n + 1 else 0;
        if (last_start < kept.len) break;
        kept = kept[0 .. kept.len - 1];
    }
    return std.fmt.allocPrint(arena, "{s}\n...", .{kept});
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "markdownToText" {
    const text = try markdownToText(testing.allocator,
        \\```zig
        \\fn add(a: u32, b: u32) u32
        \\```
        \\
        \\
        \\
        \\Adds **two** `numbers`, see [the docs](https://x.y/z).
        \\- first
        \\---
        \\[add on pkg.go.dev](https://pkg.go.dev/x)
    );
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\fn add(a: u32, b: u32) u32
        \\
        \\Adds two numbers, see the docs.
        \\first
    , text);
}

test "markdownToText wraps long lines at 90" {
    const long = "word word word word word word word word word word word word word word word word word word word word word word word word word word word word word word ";
    const text = try markdownToText(testing.allocator, long);
    defer testing.allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = lines.next().?;
    try testing.expectEqual(89, first.len);
    try testing.expect(lines.next() != null);
}

test "markupText" {
    var parsed = try json.parseFromSlice(json.Value, testing.allocator,
        \\[{"kind":"plaintext","value":" a\\nb "},"`c`",{"language":"zig","value":"d"}]
    , .{});
    defer parsed.deinit();
    const text = try markupText(testing.allocator, parsed.value);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("a\nb\n\nc\n\nd", text);
}

test "simpleInfo" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("a\nb", try simpleInfo(arena, "a\nb", 2));
    try testing.expectEqualStrings("a\n...", try simpleInfo(arena, "a\n\nc", 2));
}
