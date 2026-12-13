//! Matching for the find panel, following LiteIDE's FindEditor on top of
//! Qt 5.15:
//!
//! - Matches never cross lines (QTextDocument::find searches block by
//!   block).
//! - "Match case" off compares Unicode simple case foldings.
//! - "Match whole word only" rejects a match that has a letter or digit
//!   right before or after it; the search then resumes one character past
//!   the match's end (forward) or one character before its start (backward).
//! - A backward regular-expression search takes the last match of the line,
//!   scanning from its start, that begins at or before the offset
//!   (QString::lastIndexOf with a QRegularExpression).
//! - Replacing rewrites the matched text with QString::replace semantics:
//!   `\1`..`\99` in the replacement refer to groups that exist, anything
//!   else is literal.
//!
//! One deviation: empty regular-expression matches are skipped. Qt returns
//! them, which leaves Find Next stuck in place and makes LiteIDE's Replace
//! All loop forever.

const std = @import("std");
const uucode = @import("uucode");
const Regex = @import("Regex.zig");
const Allocator = std.mem.Allocator;

pub const Span = Regex.Span;

pub const Options = struct {
    text: []const u8,
    match_word: bool,
    match_case: bool,
    regex: bool,
};

pub const Finder = struct {
    allocator: Allocator,
    /// Owned copy of the pattern.
    text: []u8,
    match_word: bool,
    match_case: bool,
    regex: ?Regex,

    /// Fails with `error.InvalidPattern` (and fills `diagnostic`) for a bad
    /// regular expression.
    pub fn init(allocator: Allocator, options: Options, diagnostic: *Regex.Diagnostic) Regex.CompileError!Finder {
        const text = try allocator.dupe(u8, options.text);
        errdefer allocator.free(text);
        const regex: ?Regex = if (options.regex)
            try Regex.compile(allocator, options.text, .{ .caseless = !options.match_case }, diagnostic)
        else
            null;
        return .{
            .allocator = allocator,
            .text = text,
            .match_word = options.match_word,
            .match_case = options.match_case,
            .regex = regex,
        };
    }

    pub fn deinit(self: *Finder) void {
        if (self.regex) |*re| re.deinit();
        self.allocator.free(self.text);
        self.* = undefined;
    }

    /// QTextDocument's findInBlock: the first match starting at or after
    /// `offset` (forward), or the last one starting at or before it
    /// (backward). Offsets outside 0..line.len find nothing.
    pub fn findInLine(self: *Finder, line: []const u8, offset: isize, backward: bool) Allocator.Error!?Span {
        var at = offset;
        while (at >= 0 and at <= line.len) {
            const from: usize = @intCast(at);
            const span = (if (backward) try self.lastIndexOf(line, from) else try self.indexOf(line, from)) orelse return null;
            if (self.match_word and !isWholeWord(line, span, isLetterOrNumber)) {
                if (backward) {
                    if (span.start == 0) return null;
                    at = @intCast(previousStart(line, span.start));
                } else {
                    at = @intCast(if (span.end < line.len) nextEnd(line, span.end) else span.end + 1);
                }
                continue;
            }
            return span;
        }
        return null;
    }

    /// The matches LiteIDE outlines while the find panel is open
    /// (LiteEditorWidgetBase's own findInBlock): forward only, and "whole
    /// word" also treats '_' as part of a word.
    pub fn markInLine(self: *Finder, line: []const u8, offset: usize) Allocator.Error!?Span {
        var at = offset;
        while (at <= line.len) {
            const span = try self.indexOf(line, at) orelse return null;
            if (self.match_word and !isWholeWord(line, span, isIdentifierChar)) {
                at = if (span.end < line.len) nextEnd(line, span.end) else span.end + 1;
                continue;
            }
            return span;
        }
        return null;
    }

    fn indexOf(self: *Finder, line: []const u8, from: usize) Allocator.Error!?Span {
        if (self.regex) |*re| {
            if (!try re.exec(line, from, .{ .not_empty = true })) return null;
            return re.group(0).?;
        }
        var start = from;
        while (start < line.len) : (start += charLen(line, start)) {
            if (self.matchAt(line, start)) |end| return .{ .start = start, .end = end };
        }
        return null;
    }

    fn lastIndexOf(self: *Finder, line: []const u8, from: usize) Allocator.Error!?Span {
        if (self.regex) |*re| {
            var last: ?Span = null;
            var at: usize = 0;
            while (at <= line.len and try re.exec(line, at, .{ .not_empty = true })) {
                const span = re.group(0).?;
                if (span.start > from) break;
                last = span;
                at = span.end;
            }
            return last;
        }
        var start = @min(from, line.len);
        while (true) {
            if (self.matchAt(line, start)) |end| return .{ .start = start, .end = end };
            if (start == 0) return null;
            start = previousStart(line, start);
        }
    }

    /// End of a plain-text match of the pattern at `start`.
    fn matchAt(self: Finder, line: []const u8, start: usize) ?usize {
        if (self.text.len == 0) return null;
        if (self.match_case) {
            if (!std.mem.startsWith(u8, line[start..], self.text)) return null;
            return start + self.text.len;
        }
        return foldedMatch(line, start, self.text);
    }

    /// The text that replaces `matched`, a match found by this finder.
    pub fn replacement(self: *Finder, matched: []const u8, replace_text: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
        if (self.regex) |*re| return regexReplace(self.allocator, re, matched, replace_text, out);
        // QString::replace(before, after, cs): every non-overlapping
        // occurrence in the matched text.
        var i: usize = 0;
        var copied: usize = 0;
        while (i < matched.len) {
            if (self.matchAt(matched, i)) |end| {
                try out.appendSlice(self.allocator, matched[copied..i]);
                try out.appendSlice(self.allocator, replace_text);
                i = end;
                copied = end;
            } else i += charLen(matched, i);
        }
        try out.appendSlice(self.allocator, matched[copied..]);
    }
};

/// QString::replace(QRegularExpression, after) applied to `subject`.
fn regexReplace(allocator: Allocator, re: *Regex, subject: []const u8, after: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    var copied: usize = 0;
    var it = re.globalMatch(subject);
    while (try it.next()) |span| {
        try out.appendSlice(allocator, subject[copied..span.start]);
        var i: usize = 0;
        while (i < after.len) {
            if (after[i] == '\\' and i + 1 < after.len and std.ascii.isDigit(after[i + 1])) {
                var number: usize = after[i + 1] - '0';
                if (number > 0 and number <= re.capture_count) {
                    var len: usize = 2;
                    if (i + 2 < after.len and std.ascii.isDigit(after[i + 2])) {
                        const two = number * 10 + (after[i + 2] - '0');
                        if (two <= re.capture_count) {
                            number = two;
                            len = 3;
                        }
                    }
                    if (re.group(number)) |g| try out.appendSlice(allocator, subject[g.start..g.end]);
                    i += len;
                    continue;
                }
            }
            try out.append(allocator, after[i]);
            i += 1;
        }
        copied = span.end;
    }
    try out.appendSlice(allocator, subject[copied..]);
}

/// QString::contains(needle, Qt::CaseInsensitive).
pub fn containsFolded(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    var at: usize = 0;
    while (at < haystack.len) : (at += charLen(haystack, at)) {
        if (foldedMatch(haystack, at, needle) != null) return true;
    }
    return false;
}

/// QString::startsWith(prefix, Qt::CaseInsensitive).
pub fn startsWithFolded(text: []const u8, prefix: []const u8) bool {
    return prefix.len == 0 or foldedMatch(text, 0, prefix) != null;
}

/// End of `needle` matched case-insensitively at `start`, comparing simple
/// case foldings character by character.
fn foldedMatch(line: []const u8, start: usize, needle: []const u8) ?usize {
    var i: usize = 0;
    var at = start;
    while (i < needle.len) {
        if (at >= line.len) return null;
        const a = decode(needle, i);
        const b = decode(line, at);
        if (Regex.fold(a.cp) != Regex.fold(b.cp)) return null;
        i += a.len;
        at += b.len;
    }
    return at;
}

fn isWholeWord(line: []const u8, span: Span, isWordChar: fn (u32) bool) bool {
    if (span.start > 0 and isWordChar(decode(line, previousStart(line, span.start)).cp)) return false;
    if (span.end < line.len and isWordChar(decode(line, span.end).cp)) return false;
    return true;
}

/// QChar::isLetterOrNumber.
pub fn isLetterOrNumber(cp: u32) bool {
    if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp));
    if (cp > 0x10FFFF) return false;
    return switch (uucode.get(.general_category, @intCast(cp))) {
        .letter_uppercase, .letter_lowercase, .letter_titlecase, .letter_modifier, .letter_other => true,
        .number_decimal_digit, .number_letter, .number_other => true,
        else => false,
    };
}

/// LiteIDE's isIdentifierChar.
fn isIdentifierChar(cp: u32) bool {
    return cp == '_' or isLetterOrNumber(cp);
}

const Decoded = struct { cp: u32, len: usize };

fn decode(text: []const u8, i: usize) Decoded {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return .{ .cp = 0x110000 + @as(u32, text[i]), .len = 1 };
    if (i + len > text.len) return .{ .cp = 0x110000 + @as(u32, text[i]), .len = 1 };
    const cp = std.unicode.utf8Decode(text[i..][0..len]) catch return .{ .cp = 0x110000 + @as(u32, text[i]), .len = 1 };
    return .{ .cp = cp, .len = len };
}

fn charLen(text: []const u8, i: usize) usize {
    return decode(text, i).len;
}

/// One character past `i`, where a character starts.
fn nextEnd(text: []const u8, i: usize) usize {
    return i + charLen(text, i);
}

fn previousStart(text: []const u8, i: usize) usize {
    var start = i - 1;
    while (start > 0 and i - start < 4 and text[start] & 0xC0 == 0x80) start -= 1;
    if (decode(text, start).len == i - start) return start;
    return i - 1;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn finder(text: []const u8, options: struct { word: bool = false, case: bool = true, regex: bool = false }) !Finder {
    var diagnostic: Regex.Diagnostic = .{};
    return Finder.init(testing.allocator, .{ .text = text, .match_word = options.word, .match_case = options.case, .regex = options.regex }, &diagnostic);
}

fn expectFind(f: *Finder, line: []const u8, offset: isize, backward: bool, expected: ?usize) !void {
    const span = try f.findInLine(line, offset, backward);
    try testing.expectEqual(expected, if (span) |s| s.start else null);
}

test "plain search, case and whole words" {
    var f = try finder("ab", .{});
    defer f.deinit();
    try expectFind(&f, "xab ab AB", 0, false, 1);
    try expectFind(&f, "xab ab AB", 2, false, 4);
    try expectFind(&f, "xab ab AB", 9, true, 4);
    try expectFind(&f, "xab ab AB", 3, true, 1);
    try expectFind(&f, "xab ab AB", 0, true, null);

    var caseless = try finder("ab", .{ .case = false });
    defer caseless.deinit();
    try expectFind(&caseless, "xab ab AB", 5, false, 7);

    var word = try finder("ab", .{ .word = true });
    defer word.deinit();
    try expectFind(&word, "xab ab_c ab1 ab", 0, false, 4);
    try expectFind(&word, "xab ab1 ab", 10, true, 8);
    try expectFind(&word, "çab ab", 0, false, 5);

    var folding = try finder("STRASSE", .{ .case = false });
    defer folding.deinit();
    try expectFind(&folding, "die strasse", 0, false, 4);
}

test "regular expressions and backward search" {
    var f = try finder("a+", .{ .regex = true });
    defer f.deinit();
    try expectFind(&f, "baa ca", 0, false, 1);
    try expectFind(&f, "baa ca", 6, true, 5);
    // The match at 1 hides the overlapping one at 2.
    try expectFind(&f, "baa ca", 2, true, 1);

    var empty = try finder("x*", .{ .regex = true });
    defer empty.deinit();
    try expectFind(&empty, "abx", 0, false, 2);
}

test "replacement follows QString::replace" {
    var re = try finder("(\\w+)=(\\w+)", .{ .regex = true });
    defer re.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try re.replacement("key=value", "\\2:\\1 \\3 \\0 \\", &out);
    try testing.expectEqualStrings("value:key \\3 \\0 \\", out.items);

    var plain = try finder("Ab", .{ .case = false });
    defer plain.deinit();
    out.clearRetainingCapacity();
    try plain.replacement("aB", "x", &out);
    try testing.expectEqualStrings("x", out.items);
}
