//! Regular expressions for search. The syntax and matching rules follow
//! PCRE2 as Qt's QRegularExpression uses it (UTF mode, Unicode properties
//! off):
//!
//! - `\d`, `\w`, `\s`, `\b` and the POSIX classes are ASCII-only; `\h`, `\v`
//!   and `\p{..}` are Unicode.
//! - Caseless matching uses Unicode simple case folding.
//! - `^` and `$` match at the ends of the subject (a single line here).
//! - A repeated group that matches the empty string ends its loop.
//! - Backreferences to unset groups fail.
//!
//! Supported: literals and escapes (`\t \n \r \f \e \a \0oo \xhh \x{h..}
//! \Q..\E`), `.`, classes with ranges, negation, POSIX names and set escapes,
//! `\p{..}`/`\P{..}` general categories, anchors (`^ $ \A \z \Z \G \b \B`),
//! capturing, non-capturing and named groups, alternation, greedy, lazy and
//! possessive quantifiers, atomic groups, lookahead, lookbehind (bounded
//! length), numbered and named backreferences, comments and the inline
//! options `i`, `m` and `s`. Anything else is reported as a syntax error.
//!
//! The matcher is a backtracking machine with an explicit stack and a step
//! limit; hitting the limit counts as no match, as with PCRE2's match limit.

const std = @import("std");
const uucode = @import("uucode");
const Allocator = std.mem.Allocator;

const Regex = @This();

pub const Options = struct {
    caseless: bool = false,
};

/// Filled in when compiling fails with `error.InvalidPattern`.
pub const Diagnostic = struct {
    message: []const u8 = "",
    offset: usize = 0,
};

pub const CompileError = Allocator.Error || error{InvalidPattern};
pub const MatchError = Allocator.Error;

pub const Span = struct {
    start: usize,
    end: usize,
};

pub const ExecOptions = struct {
    /// Only try a match starting at `from`.
    anchored: bool = false,
    /// Reject empty matches (PCRE2_NOTEMPTY; with `anchored`, the same as
    /// PCRE2_NOTEMPTY_ATSTART).
    not_empty: bool = false,
};

const step_limit = 10_000_000;
const max_program = 200_000;
const max_repeat = 65535;
const unset = std.math.maxInt(usize);

allocator: Allocator,
program: []Inst,
classes: []Class,
/// Capturing groups, not counting the whole match (group 0).
capture_count: u32,
registers: []usize,
stack: std.ArrayList(Frame) = .empty,
steps: usize = 0,

pub fn compile(allocator: Allocator, pattern: []const u8, options: Options, diagnostic: *Diagnostic) CompileError!Regex {
    var parser: Parser = .{
        .allocator = allocator,
        .pattern = pattern,
        .caseless = options.caseless,
        .diagnostic = diagnostic,
    };
    defer parser.deinit();
    const root = try parser.parseAlternation();
    if (parser.i < pattern.len) return parser.fail("unmatched closing parenthesis", parser.i);

    var compiler: Compiler = .{ .allocator = allocator, .parser = &parser };
    defer compiler.program.deinit(allocator);
    compiler.slot_count = 2 * (parser.capture_count + 1);
    try compiler.add(.{ .save = 0 });
    try compiler.emit(root);
    try compiler.add(.{ .save = 1 });
    try compiler.add(.succeed);

    const program = try compiler.program.toOwnedSlice(allocator);
    errdefer allocator.free(program);
    const registers = try allocator.alloc(usize, compiler.slot_count);
    errdefer allocator.free(registers);
    const classes = try parser.classes.toOwnedSlice(allocator);
    return .{
        .allocator = allocator,
        .program = program,
        .classes = classes,
        .capture_count = parser.capture_count,
        .registers = registers,
    };
}

pub fn deinit(self: *Regex) void {
    for (self.classes) |class| self.allocator.free(class.ranges);
    self.allocator.free(self.classes);
    self.allocator.free(self.program);
    self.allocator.free(self.registers);
    self.stack.deinit(self.allocator);
    self.* = undefined;
}

/// Searches `text` for a match starting at or after `from`. On success the
/// groups can be read with `group` until the next call.
pub fn exec(self: *Regex, text: []const u8, from: usize, options: ExecOptions) MatchError!bool {
    self.steps = 0;
    var start = from;
    while (start <= text.len) {
        @memset(self.registers, unset);
        self.stack.clearRetainingCapacity();
        const machine: Machine = .{ .regex = self, .text = text, .search_start = from };
        const result = machine.run(0, start, null, if (options.not_empty) start else null) catch |err| switch (err) {
            error.MatchLimit => return false,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (result != null) return true;
        if (options.anchored or start == text.len) return false;
        start += decode(text, start).len;
    }
    return false;
}

/// The span of group `index` (0 is the whole match) from the last
/// successful `exec`, or null if the group did not take part.
pub fn group(self: Regex, index: usize) ?Span {
    const start = self.registers[2 * index];
    const end = self.registers[2 * index + 1];
    if (start == unset or end == unset) return null;
    return .{ .start = start, .end = end };
}

/// Iterates over successive non-overlapping matches the way
/// QRegularExpression::globalMatch does: after an empty match the next one
/// must not be empty at the same place, or else the search moves on by one
/// character.
pub const GlobalIterator = struct {
    regex: *Regex,
    text: []const u8,
    offset: usize = 0,
    previous_empty: bool = false,
    done: bool = false,

    pub fn next(it: *GlobalIterator) MatchError!?Span {
        if (it.done) return null;
        if (it.previous_empty) {
            if (try it.regex.exec(it.text, it.offset, .{ .anchored = true, .not_empty = true })) {
                return it.found();
            }
            if (it.offset >= it.text.len) {
                it.done = true;
                return null;
            }
            it.offset += decode(it.text, it.offset).len;
        }
        if (it.offset > it.text.len or !try it.regex.exec(it.text, it.offset, .{})) {
            it.done = true;
            return null;
        }
        return it.found();
    }

    fn found(it: *GlobalIterator) Span {
        const span = it.regex.group(0).?;
        it.offset = span.end;
        it.previous_empty = span.start == span.end;
        return span;
    }
};

pub fn globalMatch(self: *Regex, text: []const u8) GlobalIterator {
    return .{ .regex = self, .text = text };
}

// ---------------------------------------------------------------------------
// Characters
// ---------------------------------------------------------------------------

/// Decoded character. Bytes that are not valid UTF-8 decode one at a time
/// to values above the Unicode range, so they only match themselves.
const Decoded = struct {
    cp: u32,
    len: u3,
};

const invalid_base: u32 = 0x110000;

fn decode(text: []const u8, i: usize) Decoded {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return .{ .cp = invalid_base + text[i], .len = 1 };
    if (i + len > text.len) return .{ .cp = invalid_base + text[i], .len = 1 };
    const cp = std.unicode.utf8Decode(text[i..][0..len]) catch return .{ .cp = invalid_base + text[i], .len = 1 };
    return .{ .cp = cp, .len = len };
}

/// Start of the character that ends at `i`.
fn previousStart(text: []const u8, i: usize) usize {
    var start = i - 1;
    while (start > 0 and i - start < 4 and text[start] & 0xC0 == 0x80) start -= 1;
    if (decode(text, start).len == i - start) return start;
    return i - 1;
}

pub fn fold(cp: u32) u32 {
    if (cp < 0x80) return std.ascii.toLower(@intCast(cp));
    if (cp >= invalid_base) return cp;
    return uucode.get(.case_folding_simple, @intCast(cp));
}

fn isAsciiWord(cp: u32) bool {
    return cp < 0x80 and (std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_');
}

fn category(cp: u32) ?uucode.types.GeneralCategory {
    if (cp >= invalid_base) return null;
    return uucode.get(.general_category, @intCast(cp));
}

// ---------------------------------------------------------------------------
// Program
// ---------------------------------------------------------------------------

const Assertion = enum {
    line_start,
    line_end,
    text_start,
    text_end,
    search_start,
    word_boundary,
    not_word_boundary,
};

const Inst = union(enum) {
    char: u32,
    /// Matches a character whose case folding is this value.
    char_fold: u32,
    /// Any character but a newline.
    any,
    class: u32,
    assert: Assertion,
    /// Tries `first`, then `second` on backtracking.
    split: [2]u32,
    jump: u32,
    /// Sets a register to the current position.
    save: u32,
    /// End of a loop body that may match the empty string: leaves the loop
    /// if the iteration did not advance from the position in `slot`.
    loop: struct { slot: u32, again: u32, exit: u32 },
    backref: struct { group: u32, fold: bool },
    /// The body follows and ends with `succeed`; execution continues at
    /// `next`. Lookbehind tries bodies of `min`..`max` characters.
    look: struct { behind: bool, negate: bool, next: u32, min: u32, max: u32 },
    atomic: u32,
    succeed,
};

const Range = struct {
    first: u32,
    last: u32,
};

const Class = struct {
    /// Sorted and merged; holds folded values too when `fold` is set.
    ranges: []Range,
    /// Bit per general category that matches.
    categories: u32,
    negated: bool,
    fold: bool,

    fn matches(class: Class, cp: u32) bool {
        const key = if (class.fold) Regex.fold(cp) else cp;
        var hit = contains(class.ranges, key);
        if (!hit and class.categories != 0) {
            if (category(cp)) |cat| hit = class.categories & (@as(u32, 1) << @backingInt(cat)) != 0;
        }
        return hit != class.negated;
    }

    fn contains(ranges: []const Range, cp: u32) bool {
        var lo: usize = 0;
        var hi: usize = ranges.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (cp < ranges[mid].first) {
                hi = mid;
            } else if (cp > ranges[mid].last) {
                lo = mid + 1;
            } else return true;
        }
        return false;
    }
};

const Frame = union(enum) {
    branch: struct { pc: u32, pos: usize },
    restore: struct { slot: u32, value: usize },
};

const Machine = struct {
    regex: *Regex,
    text: []const u8,
    search_start: usize,

    const Error = Allocator.Error || error{MatchLimit};

    /// Runs from `start_pc` until a `succeed`; returns the end position.
    /// A success leaves its register changes undoable on the stack.
    fn run(m: Machine, start_pc: u32, start_pos: usize, required_end: ?usize, reject_end: ?usize) Error!?usize {
        const re = m.regex;
        const text = m.text;
        const base = re.stack.items.len;
        var pc = start_pc;
        var pos = start_pos;
        while (true) {
            re.steps += 1;
            if (re.steps > step_limit) return error.MatchLimit;
            const ok = switch (re.program[pc]) {
                .char => |c| ok: {
                    if (pos >= text.len) break :ok false;
                    const d = decode(text, pos);
                    if (d.cp != c) break :ok false;
                    pos += d.len;
                    pc += 1;
                    break :ok true;
                },
                .char_fold => |c| ok: {
                    if (pos >= text.len) break :ok false;
                    const d = decode(text, pos);
                    if (fold(d.cp) != c) break :ok false;
                    pos += d.len;
                    pc += 1;
                    break :ok true;
                },
                .any => ok: {
                    if (pos >= text.len or text[pos] == '\n') break :ok false;
                    pos += decode(text, pos).len;
                    pc += 1;
                    break :ok true;
                },
                .class => |index| ok: {
                    if (pos >= text.len) break :ok false;
                    const d = decode(text, pos);
                    if (!re.classes[index].matches(d.cp)) break :ok false;
                    pos += d.len;
                    pc += 1;
                    break :ok true;
                },
                .assert => |assertion| ok: {
                    if (!m.assertionHolds(assertion, pos)) break :ok false;
                    pc += 1;
                    break :ok true;
                },
                .split => |targets| ok: {
                    try re.stack.append(re.allocator, .{ .branch = .{ .pc = targets[1], .pos = pos } });
                    pc = targets[0];
                    break :ok true;
                },
                .jump => |target| ok: {
                    pc = target;
                    break :ok true;
                },
                .save => |slot| ok: {
                    try re.stack.append(re.allocator, .{ .restore = .{ .slot = slot, .value = re.registers[slot] } });
                    re.registers[slot] = pos;
                    pc += 1;
                    break :ok true;
                },
                .loop => |loop| ok: {
                    pc = if (re.registers[loop.slot] == pos) loop.exit else loop.again;
                    break :ok true;
                },
                .backref => |ref| ok: {
                    const span = re.group(ref.group) orelse break :ok false;
                    const end = m.matchText(text[span.start..span.end], pos, ref.fold) orelse break :ok false;
                    pos = end;
                    pc += 1;
                    break :ok true;
                },
                .look => |look| ok: {
                    const mark = re.stack.items.len;
                    const matched = if (look.behind) try m.lookBehind(pc + 1, pos, look.min, look.max) else try m.run(pc + 1, pos, null, null) != null;
                    if (look.negate) {
                        if (matched) {
                            m.unwind(mark);
                            break :ok false;
                        }
                    } else if (!matched) break :ok false;
                    pc = look.next;
                    break :ok true;
                },
                .atomic => |next| ok: {
                    const end = try m.run(pc + 1, pos, null, null) orelse break :ok false;
                    pos = end;
                    pc = next;
                    break :ok true;
                },
                .succeed => ok: {
                    if (required_end) |end| if (pos != end) break :ok false;
                    if (reject_end) |end| if (pos == end) break :ok false;
                    m.keepRestores(base);
                    return pos;
                },
            };
            if (ok) continue;

            while (true) {
                if (re.stack.items.len == base) return null;
                switch (re.stack.pop().?) {
                    .restore => |r| re.registers[r.slot] = r.value,
                    .branch => |b| {
                        pc = b.pc;
                        pos = b.pos;
                        break;
                    },
                }
            }
        }
    }

    fn lookBehind(m: Machine, body: u32, pos: usize, min: u32, max: u32) Error!bool {
        var start = pos;
        var count: u32 = 0;
        while (true) {
            if (count >= min) {
                if (try m.run(body, start, pos, null) != null) return true;
            }
            if (count == max or start == 0) return false;
            start = previousStart(m.text, start);
            count += 1;
        }
    }

    /// Drops the branches above `base`, keeping the register restores.
    fn keepRestores(m: Machine, base: usize) void {
        const stack = &m.regex.stack;
        var kept = base;
        for (stack.items[base..]) |frame| {
            if (frame == .restore) {
                stack.items[kept] = frame;
                kept += 1;
            }
        }
        stack.shrinkRetainingCapacity(kept);
    }

    /// Undoes the register changes above `mark`.
    fn unwind(m: Machine, mark: usize) void {
        const re = m.regex;
        while (re.stack.items.len > mark) {
            switch (re.stack.pop().?) {
                .restore => |r| re.registers[r.slot] = r.value,
                .branch => {},
            }
        }
    }

    fn matchText(m: Machine, expected: []const u8, pos: usize, caseless: bool) ?usize {
        if (!caseless) {
            if (!std.mem.startsWith(u8, m.text[pos..], expected)) return null;
            return pos + expected.len;
        }
        var i: usize = 0;
        var at = pos;
        while (i < expected.len) {
            if (at >= m.text.len) return null;
            const a = decode(expected, i);
            const b = decode(m.text, at);
            if (fold(a.cp) != fold(b.cp)) return null;
            i += a.len;
            at += b.len;
        }
        return at;
    }

    fn assertionHolds(m: Machine, assertion: Assertion, pos: usize) bool {
        const text = m.text;
        return switch (assertion) {
            .line_start, .text_start => pos == 0,
            .line_end => pos == text.len or (pos + 1 == text.len and text[pos] == '\n'),
            .text_end => pos == text.len,
            .search_start => pos == m.search_start,
            .word_boundary, .not_word_boundary => boundary: {
                const before = pos > 0 and isAsciiWord(decode(text, previousStart(text, pos)).cp);
                const after = pos < text.len and isAsciiWord(decode(text, pos).cp);
                break :boundary (before != after) == (assertion == .word_boundary);
            },
        };
    }
};

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

const Node = union(enum) {
    empty,
    char: struct { cp: u32, fold: bool },
    any,
    class: u32,
    assert: Assertion,
    group: struct { index: ?u32, child: u32 },
    concat: List,
    alternation: List,
    repeat: struct { child: u32, min: u32, max: ?u32, mode: RepeatMode },
    backref: struct { group: u32, fold: bool, offset: usize },
    named_backref: struct { name: Text, fold: bool, offset: usize },
    look: struct { behind: bool, negate: bool, child: u32 },
    atomic: u32,
};

const List = struct { start: u32, len: u32 };
const Text = struct { start: usize, end: usize };
const RepeatMode = enum { greedy, lazy, possessive };

const Name = struct {
    name: Text,
    group: u32,
};

const Parser = struct {
    allocator: Allocator,
    pattern: []const u8,
    i: usize = 0,
    caseless: bool,
    diagnostic: *Diagnostic,
    nodes: std.ArrayList(Node) = .empty,
    lists: std.ArrayList(u32) = .empty,
    classes: std.ArrayList(Class) = .empty,
    names: std.ArrayList(Name) = .empty,
    capture_count: u32 = 0,

    fn deinit(p: *Parser) void {
        for (p.classes.items) |class| p.allocator.free(class.ranges);
        p.classes.deinit(p.allocator);
        p.nodes.deinit(p.allocator);
        p.lists.deinit(p.allocator);
        p.names.deinit(p.allocator);
    }

    fn fail(p: *Parser, message: []const u8, offset: usize) error{InvalidPattern} {
        p.diagnostic.* = .{ .message = message, .offset = offset };
        return error.InvalidPattern;
    }

    fn addNode(p: *Parser, node: Node) Allocator.Error!u32 {
        try p.nodes.append(p.allocator, node);
        return @intCast(p.nodes.items.len - 1);
    }

    fn addList(p: *Parser, items: []const u32) Allocator.Error!List {
        const start: u32 = @intCast(p.lists.items.len);
        try p.lists.appendSlice(p.allocator, items);
        return .{ .start = start, .len = @intCast(items.len) };
    }

    fn peek(p: *Parser) ?u8 {
        return if (p.i < p.pattern.len) p.pattern[p.i] else null;
    }

    fn startsWith(p: *Parser, prefix: []const u8) bool {
        return std.mem.startsWith(u8, p.pattern[p.i..], prefix);
    }

    fn parseAlternation(p: *Parser) CompileError!u32 {
        var branches: std.ArrayList(u32) = .empty;
        defer branches.deinit(p.allocator);
        while (true) {
            try branches.append(p.allocator, try p.parseConcat());
            if (p.peek() != '|') break;
            p.i += 1;
        }
        if (branches.items.len == 1) return branches.items[0];
        return p.addNode(.{ .alternation = try p.addList(branches.items) });
    }

    fn parseConcat(p: *Parser) CompileError!u32 {
        var items: std.ArrayList(u32) = .empty;
        defer items.deinit(p.allocator);
        // Whether the last item can take a quantifier.
        var repeatable = false;
        while (p.peek()) |c| {
            if (c == '|' or c == ')') break;
            const quantifier_start = p.i;
            if (try p.parseQuantifier()) |q| {
                if (!repeatable) return p.fail("quantifier does not follow a repeatable item", quantifier_start);
                const last = &items.items[items.items.len - 1];
                last.* = try p.addNode(.{ .repeat = .{ .child = last.*, .min = q.min, .max = q.max, .mode = q.mode } });
                repeatable = false;
                continue;
            }
            repeatable = try p.parseAtom(&items);
        }
        return switch (items.items.len) {
            0 => p.addNode(.empty),
            1 => items.items[0],
            else => p.addNode(.{ .concat = try p.addList(items.items) }),
        };
    }

    const Quantifier = struct { min: u32, max: ?u32, mode: RepeatMode };

    fn parseQuantifier(p: *Parser) CompileError!?Quantifier {
        const c = p.peek() orelse return null;
        var q: Quantifier = switch (c) {
            '*' => .{ .min = 0, .max = null, .mode = .greedy },
            '+' => .{ .min = 1, .max = null, .mode = .greedy },
            '?' => .{ .min = 0, .max = 1, .mode = .greedy },
            '{' => (try p.parseBraces()) orelse return null,
            else => return null,
        };
        if (c != '{') p.i += 1;
        if (p.peek() == '?') {
            q.mode = .lazy;
            p.i += 1;
        } else if (p.peek() == '+') {
            q.mode = .possessive;
            p.i += 1;
        }
        return q;
    }

    /// `{n}`, `{n,}` or `{n,m}`; anything else is a literal `{`. Consumes
    /// the braces on success.
    fn parseBraces(p: *Parser) CompileError!?Quantifier {
        const start = p.i;
        var j = p.i + 1;
        const min = p.number(&j) orelse return null;
        var max: ?u32 = min;
        if (j < p.pattern.len and p.pattern[j] == ',') {
            j += 1;
            max = if (j < p.pattern.len and std.ascii.isDigit(p.pattern[j])) p.number(&j) else null;
        }
        if (j >= p.pattern.len or p.pattern[j] != '}') return null;
        if (min > max_repeat or (max != null and max.? > max_repeat)) return p.fail("number too big in {} quantifier", start);
        if (max != null and max.? < min) return p.fail("numbers out of order in {} quantifier", start);
        p.i = j + 1;
        return .{ .min = min, .max = max, .mode = .greedy };
    }

    fn number(p: *Parser, j: *usize) ?u32 {
        const start = j.*;
        var value: u32 = 0;
        while (j.* < p.pattern.len and std.ascii.isDigit(p.pattern[j.*])) : (j.* += 1) {
            value = value *| 10 +| (p.pattern[j.*] - '0');
        }
        return if (j.* == start) null else value;
    }

    /// Appends the atom at the cursor to `items`; returns whether it can be
    /// repeated.
    fn parseAtom(p: *Parser, items: *std.ArrayList(u32)) CompileError!bool {
        const c = p.pattern[p.i];
        switch (c) {
            '(' => {
                const node = try p.parseGroup() orelse return false;
                try items.append(p.allocator, node);
                return true;
            },
            '[' => {
                p.i += 1;
                try items.append(p.allocator, try p.addNode(.{ .class = try p.parseClass() }));
                return true;
            },
            '.' => {
                p.i += 1;
                try items.append(p.allocator, try p.addNode(.any));
                return true;
            },
            '^', '$' => {
                p.i += 1;
                try items.append(p.allocator, try p.addNode(.{ .assert = if (c == '^') .line_start else .line_end }));
                return true;
            },
            '\\' => return p.parseEscape(items),
            else => {
                const cp = try p.literal();
                try items.append(p.allocator, try p.addNode(.{ .char = .{ .cp = cp, .fold = p.caseless } }));
                return true;
            },
        }
    }

    fn literal(p: *Parser) CompileError!u32 {
        const len = std.unicode.utf8ByteSequenceLength(p.pattern[p.i]) catch return p.fail("UTF-8 error in pattern", p.i);
        if (p.i + len > p.pattern.len) return p.fail("UTF-8 error in pattern", p.i);
        const cp = std.unicode.utf8Decode(p.pattern[p.i..][0..len]) catch return p.fail("UTF-8 error in pattern", p.i);
        p.i += len;
        return cp;
    }

    /// Returns null for constructs that add no node: comments and option
    /// settings.
    fn parseGroup(p: *Parser) CompileError!?u32 {
        const open = p.i;
        p.i += 1;
        var index: ?u32 = null;
        var kind: enum { group, look_ahead, look_behind, atomic } = .group;
        var negate = false;
        const saved_caseless = p.caseless;

        if (p.peek() == '?') {
            p.i += 1;
            if (p.startsWith(":")) {
                p.i += 1;
            } else if (p.startsWith("=") or p.startsWith("!")) {
                kind = .look_ahead;
                negate = p.pattern[p.i] == '!';
                p.i += 1;
            } else if (p.startsWith("<=") or p.startsWith("<!")) {
                kind = .look_behind;
                negate = p.pattern[p.i + 1] == '!';
                p.i += 2;
            } else if (p.startsWith(">")) {
                kind = .atomic;
                p.i += 1;
            } else if (p.startsWith("#")) {
                const end = std.mem.indexOfScalarPos(u8, p.pattern, p.i, ')') orelse return p.fail("missing ) after (?# comment", open);
                p.i = end + 1;
                return null;
            } else if (p.startsWith("P=")) {
                p.i += 2;
                const name = try p.parseName(')');
                return try p.addNode(.{ .named_backref = .{ .name = name, .fold = p.caseless, .offset = open } });
            } else if (p.startsWith("<") or p.startsWith("P<") or p.startsWith("'")) {
                if (p.pattern[p.i] == 'P') p.i += 1;
                const close: u8 = if (p.pattern[p.i] == '<') '>' else '\'';
                p.i += 1;
                const name = try p.parseName(close);
                for (p.names.items) |existing| {
                    if (std.mem.eql(u8, p.textOf(existing.name), p.textOf(name))) return p.fail("two named subpatterns have the same name", open);
                }
                p.capture_count += 1;
                index = p.capture_count;
                try p.names.append(p.allocator, .{ .name = name, .group = p.capture_count });
            } else {
                // Inline options: (?i) applies to the rest of the enclosing
                // group, (?i:...) to its own body.
                var on = true;
                var caseless = p.caseless;
                while (p.peek()) |c| : (p.i += 1) {
                    switch (c) {
                        'i' => caseless = on,
                        'm', 's' => {},
                        '-' => on = false,
                        ')', ':' => break,
                        else => return p.fail("unrecognized character after (? or (?-", p.i),
                    }
                } else return p.fail("missing closing parenthesis", open);
                if (p.pattern[p.i] == ')') {
                    p.i += 1;
                    p.caseless = caseless;
                    return null;
                }
                p.i += 1;
                p.caseless = caseless;
            }
        } else {
            p.capture_count += 1;
            index = p.capture_count;
        }

        const body = try p.parseAlternation();
        if (p.peek() != ')') return p.fail("missing closing parenthesis", open);
        p.i += 1;
        p.caseless = saved_caseless;
        return switch (kind) {
            .group => try p.addNode(.{ .group = .{ .index = index, .child = body } }),
            .look_ahead, .look_behind => try p.addNode(.{ .look = .{ .behind = kind == .look_behind, .negate = negate, .child = body } }),
            .atomic => try p.addNode(.{ .atomic = body }),
        };
    }

    fn parseName(p: *Parser, close: u8) CompileError!Text {
        const start = p.i;
        while (p.peek()) |c| : (p.i += 1) {
            if (c == close) break;
            if (!(std.ascii.isAlphanumeric(c) or c == '_')) return p.fail("syntax error in subpattern name (missing terminator?)", p.i);
        } else return p.fail("syntax error in subpattern name (missing terminator?)", start);
        if (p.i == start or std.ascii.isDigit(p.pattern[start])) return p.fail("subpattern name expected", start);
        p.i += 1;
        return .{ .start = start, .end = p.i - 1 };
    }

    fn textOf(p: *Parser, text: Text) []const u8 {
        return p.pattern[text.start..text.end];
    }

    fn parseEscape(p: *Parser, items: *std.ArrayList(u32)) CompileError!bool {
        const start = p.i;
        p.i += 1;
        const c = p.peek() orelse return p.fail("\\ at end of pattern", start);
        switch (c) {
            'b', 'B', 'A', 'z', 'Z', 'G' => {
                p.i += 1;
                const assertion: Assertion = switch (c) {
                    'b' => .word_boundary,
                    'B' => .not_word_boundary,
                    'A' => .text_start,
                    'z' => .text_end,
                    'Z' => .line_end,
                    else => .search_start,
                };
                try items.append(p.allocator, try p.addNode(.{ .assert = assertion }));
                return true;
            },
            '1'...'9' => {
                var j = p.i;
                const n = p.number(&j).?;
                p.i = j;
                try items.append(p.allocator, try p.addNode(.{ .backref = .{ .group = n, .fold = p.caseless, .offset = start } }));
                return true;
            },
            'g' => {
                p.i += 1;
                const braced = p.peek() == '{';
                if (braced) p.i += 1;
                var j = p.i;
                const n = p.number(&j) orelse {
                    if (!braced) return p.fail("a numbered reference must not be zero", start);
                    const name = try p.parseName('}');
                    try items.append(p.allocator, try p.addNode(.{ .named_backref = .{ .name = name, .fold = p.caseless, .offset = start } }));
                    return true;
                };
                p.i = j;
                if (braced) {
                    if (p.peek() != '}') return p.fail("\\g is not followed by a braced, angle-bracketed, or quoted name/number or by a plain number", start);
                    p.i += 1;
                }
                if (n == 0) return p.fail("a numbered reference must not be zero", start);
                try items.append(p.allocator, try p.addNode(.{ .backref = .{ .group = n, .fold = p.caseless, .offset = start } }));
                return true;
            },
            'k' => {
                p.i += 1;
                const close: u8 = switch (p.peek() orelse 0) {
                    '<' => '>',
                    '{' => '}',
                    '\'' => '\'',
                    else => return p.fail("\\k is not followed by a braced, angle-bracketed, or quoted name", start),
                };
                p.i += 1;
                const name = try p.parseName(close);
                try items.append(p.allocator, try p.addNode(.{ .named_backref = .{ .name = name, .fold = p.caseless, .offset = start } }));
                return true;
            },
            'Q' => {
                p.i += 1;
                const end = std.mem.indexOfPos(u8, p.pattern, p.i, "\\E") orelse p.pattern.len;
                var added = false;
                while (p.i < end) {
                    const cp = try p.literal();
                    try items.append(p.allocator, try p.addNode(.{ .char = .{ .cp = cp, .fold = p.caseless } }));
                    added = true;
                }
                p.i = @min(end + 2, p.pattern.len);
                return added;
            },
            'E' => {
                p.i += 1;
                return false;
            },
            else => {
                p.i = start;
                switch (try p.classEscape(false)) {
                    .char => |cp| try items.append(p.allocator, try p.addNode(.{ .char = .{ .cp = cp, .fold = p.caseless } })),
                    .set => |set| try items.append(p.allocator, try p.addNode(.{ .class = try p.finishClass(set, false) })),
                }
                return true;
            },
        }
    }

    const Escape = union(enum) {
        char: u32,
        set: Set,
    };

    /// Characters added to a class while it is parsed.
    const Set = struct {
        ranges: std.ArrayList(Range) = .empty,
        categories: u32 = 0,
    };

    /// An escape that stands for a character or a set, at the backslash.
    fn classEscape(p: *Parser, in_class: bool) CompileError!Escape {
        const start = p.i;
        p.i += 1;
        const c = p.peek() orelse return p.fail("\\ at end of pattern", start);
        p.i += 1;
        switch (c) {
            't' => return .{ .char = '\t' },
            'n' => return .{ .char = '\n' },
            'r' => return .{ .char = '\r' },
            'f' => return .{ .char = 0x0C },
            'e' => return .{ .char = 0x1B },
            'a' => return .{ .char = 0x07 },
            'b' => if (in_class) return .{ .char = 0x08 },
            '0' => {
                var value: u32 = 0;
                var n: usize = 0;
                while (n < 2 and p.i < p.pattern.len and p.pattern[p.i] >= '0' and p.pattern[p.i] <= '7') : (n += 1) {
                    value = value * 8 + (p.pattern[p.i] - '0');
                    p.i += 1;
                }
                return .{ .char = value };
            },
            'x' => {
                if (p.peek() == '{') {
                    const end = std.mem.indexOfScalarPos(u8, p.pattern, p.i, '}') orelse return p.fail("missing } after \\x{", start);
                    const value = std.fmt.parseInt(u32, p.pattern[p.i + 1 .. end], 16) catch return p.fail("non-hex character in \\x{} (closing brace missing?)", start);
                    if (value > 0x10FFFF or (value >= 0xD800 and value <= 0xDFFF)) return p.fail("character code point value in \\x{} or \\o{} is too large", start);
                    p.i = end + 1;
                    return .{ .char = value };
                }
                var value: u32 = 0;
                var n: usize = 0;
                while (n < 2 and p.i < p.pattern.len and std.ascii.isHex(p.pattern[p.i])) : (n += 1) {
                    value = value * 16 + (std.fmt.charToDigit(p.pattern[p.i], 16) catch unreachable);
                    p.i += 1;
                }
                return .{ .char = value };
            },
            'd', 'D', 'w', 'W', 's', 'S', 'h', 'H', 'v', 'V' => {
                var set: Set = .{};
                errdefer set.ranges.deinit(p.allocator);
                const ranges: []const Range = switch (std.ascii.toLower(c)) {
                    'd' => &digit_ranges,
                    'w' => &word_ranges,
                    's' => &space_ranges,
                    'h' => &horizontal_space_ranges,
                    else => &vertical_space_ranges,
                };
                if (std.ascii.isUpper(c)) {
                    try appendComplement(p.allocator, &set.ranges, ranges);
                } else {
                    try set.ranges.appendSlice(p.allocator, ranges);
                }
                return .{ .set = set };
            },
            'p', 'P' => {
                var negate = c == 'P';
                var name: []const u8 = undefined;
                if (p.peek() == '{') {
                    const end = std.mem.indexOfScalarPos(u8, p.pattern, p.i, '}') orelse return p.fail("malformed \\P or \\p sequence", start);
                    name = p.pattern[p.i + 1 .. end];
                    p.i = end + 1;
                    if (name.len > 0 and name[0] == '^') {
                        negate = !negate;
                        name = name[1..];
                    }
                } else {
                    if (p.i >= p.pattern.len) return p.fail("malformed \\P or \\p sequence", start);
                    name = p.pattern[p.i .. p.i + 1];
                    p.i += 1;
                }
                var mask = categoryMask(name) orelse return p.fail("unknown property name after \\P or \\p", start);
                if (negate) mask = ~mask & all_categories;
                return .{ .set = .{ .categories = mask } };
            },
            else => {
                if (std.ascii.isAlphanumeric(c)) return p.fail("unrecognized character follows \\", start);
                p.i -= 1;
                return .{ .char = try p.literal() };
            },
        }
        return p.fail("unrecognized character follows \\", start);
    }

    /// At the character after `[`.
    fn parseClass(p: *Parser) CompileError!u32 {
        const open = p.i - 1;
        var negated = false;
        if (p.peek() == '^') {
            negated = true;
            p.i += 1;
        }
        var set: Set = .{};
        defer set.ranges.deinit(p.allocator);
        var first = true;
        while (true) : (first = false) {
            const c = p.peek() orelse return p.fail("missing terminating ] for character class", open);
            if (c == ']' and !first) {
                p.i += 1;
                break;
            }
            if (c == '[' and (p.startsWith("[:") or p.startsWith("[:^"))) {
                if (try p.posixClass(&set)) continue;
            }
            const item = try p.classItem();
            switch (item) {
                .set => |s| {
                    var other = s;
                    defer other.ranges.deinit(p.allocator);
                    try set.ranges.appendSlice(p.allocator, other.ranges.items);
                    set.categories |= other.categories;
                },
                .char => |low| {
                    if (p.startsWith("-") and p.i + 1 < p.pattern.len and p.pattern[p.i + 1] != ']') {
                        const dash = p.i;
                        p.i += 1;
                        const high_item = try p.classItem();
                        switch (high_item) {
                            .char => |high| {
                                if (high < low) return p.fail("range out of order in character class", dash);
                                try set.ranges.append(p.allocator, .{ .first = low, .last = high });
                            },
                            .set => |s| {
                                var other = s;
                                other.ranges.deinit(p.allocator);
                                return p.fail("invalid range in character class", dash);
                            },
                        }
                    } else {
                        try set.ranges.append(p.allocator, .{ .first = low, .last = low });
                    }
                },
            }
        }
        const result = try p.finishClass(set, negated);
        set = .{};
        return result;
    }

    fn classItem(p: *Parser) CompileError!Escape {
        if (p.pattern[p.i] == '\\') return p.classEscape(true);
        return .{ .char = try p.literal() };
    }

    fn posixClass(p: *Parser, set: *Set) CompileError!bool {
        var j = p.i + 2;
        var negate = false;
        if (j < p.pattern.len and p.pattern[j] == '^') {
            negate = true;
            j += 1;
        }
        const end = std.mem.indexOfPos(u8, p.pattern, j, ":]") orelse return false;
        const name = p.pattern[j..end];
        const ranges: []const Range = for (posix_classes) |entry| {
            if (std.mem.eql(u8, entry.name, name)) break entry.ranges;
        } else return p.fail("unknown POSIX class name", p.i);
        if (negate) {
            try appendComplement(p.allocator, &set.ranges, ranges);
        } else {
            try set.ranges.appendSlice(p.allocator, ranges);
        }
        p.i = end + 2;
        return true;
    }

    /// Normalizes `set` into a class; takes ownership of its ranges.
    fn finishClass(p: *Parser, set: Set, negated: bool) CompileError!u32 {
        var ranges = set.ranges;
        defer ranges.deinit(p.allocator);
        if (p.caseless) {
            // Holds every folded value, so the folded input can be looked up.
            const count = ranges.items.len;
            for (0..count) |r| {
                const range = ranges.items[r];
                var cp = range.first;
                while (cp <= @min(range.last, fold_limit)) : (cp += 1) {
                    const folded = fold(cp);
                    if (folded != cp) try ranges.append(p.allocator, .{ .first = folded, .last = folded });
                }
            }
        }
        std.mem.sort(Range, ranges.items, {}, struct {
            fn lessThan(_: void, a: Range, b: Range) bool {
                return a.first < b.first;
            }
        }.lessThan);
        var merged: std.ArrayList(Range) = .empty;
        errdefer merged.deinit(p.allocator);
        for (ranges.items) |range| {
            if (merged.items.len > 0 and range.first <= merged.items[merged.items.len - 1].last +| 1) {
                const last = &merged.items[merged.items.len - 1];
                last.last = @max(last.last, range.last);
            } else try merged.append(p.allocator, range);
        }
        const owned = try merged.toOwnedSlice(p.allocator);
        errdefer p.allocator.free(owned);
        try p.classes.append(p.allocator, .{ .ranges = owned, .categories = set.categories, .negated = negated, .fold = p.caseless });
        return @intCast(p.classes.items.len - 1);
    }
};

/// No code point above this has a different case folding.
const fold_limit = 0x1F000;
const max_cp: u32 = 0x10FFFF;

const digit_ranges = [_]Range{.{ .first = '0', .last = '9' }};
const word_ranges = [_]Range{ .{ .first = '0', .last = '9' }, .{ .first = 'A', .last = 'Z' }, .{ .first = '_', .last = '_' }, .{ .first = 'a', .last = 'z' } };
const space_ranges = [_]Range{ .{ .first = '\t', .last = '\r' }, .{ .first = ' ', .last = ' ' } };
const horizontal_space_ranges = [_]Range{
    .{ .first = '\t', .last = '\t' },     .{ .first = ' ', .last = ' ' },       .{ .first = 0xA0, .last = 0xA0 },
    .{ .first = 0x1680, .last = 0x1680 }, .{ .first = 0x180E, .last = 0x180E }, .{ .first = 0x2000, .last = 0x200A },
    .{ .first = 0x202F, .last = 0x202F }, .{ .first = 0x205F, .last = 0x205F }, .{ .first = 0x3000, .last = 0x3000 },
};
const vertical_space_ranges = [_]Range{ .{ .first = '\n', .last = '\r' }, .{ .first = 0x85, .last = 0x85 }, .{ .first = 0x2028, .last = 0x2029 } };

const posix_classes = [_]struct { name: []const u8, ranges: []const Range }{
    .{ .name = "alpha", .ranges = &.{ .{ .first = 'A', .last = 'Z' }, .{ .first = 'a', .last = 'z' } } },
    .{ .name = "digit", .ranges = &digit_ranges },
    .{ .name = "alnum", .ranges = &.{ .{ .first = '0', .last = '9' }, .{ .first = 'A', .last = 'Z' }, .{ .first = 'a', .last = 'z' } } },
    .{ .name = "upper", .ranges = &.{.{ .first = 'A', .last = 'Z' }} },
    .{ .name = "lower", .ranges = &.{.{ .first = 'a', .last = 'z' }} },
    .{ .name = "space", .ranges = &space_ranges },
    .{ .name = "blank", .ranges = &.{ .{ .first = '\t', .last = '\t' }, .{ .first = ' ', .last = ' ' } } },
    .{ .name = "punct", .ranges = &.{ .{ .first = '!', .last = '/' }, .{ .first = ':', .last = '@' }, .{ .first = '[', .last = '`' }, .{ .first = '{', .last = '~' } } },
    .{ .name = "print", .ranges = &.{.{ .first = ' ', .last = '~' }} },
    .{ .name = "graph", .ranges = &.{.{ .first = '!', .last = '~' }} },
    .{ .name = "cntrl", .ranges = &.{ .{ .first = 0, .last = 0x1F }, .{ .first = 0x7F, .last = 0x7F } } },
    .{ .name = "xdigit", .ranges = &.{ .{ .first = '0', .last = '9' }, .{ .first = 'A', .last = 'F' }, .{ .first = 'a', .last = 'f' } } },
    .{ .name = "word", .ranges = &word_ranges },
    .{ .name = "ascii", .ranges = &.{.{ .first = 0, .last = 0x7F }} },
};

/// Appends the complement of sorted, disjoint `ranges` over all code points
/// (invalid bytes included).
fn appendComplement(allocator: Allocator, out: *std.ArrayList(Range), ranges: []const Range) Allocator.Error!void {
    var next: u32 = 0;
    for (ranges) |range| {
        if (range.first > next) try out.append(allocator, .{ .first = next, .last = range.first - 1 });
        next = range.last + 1;
    }
    try out.append(allocator, .{ .first = next, .last = invalid_base + 0xFF });
}

const all_categories: u32 = (1 << std.enums.values(uucode.types.GeneralCategory).len) - 1;

fn categoryMask(name: []const u8) ?u32 {
    const Cat = uucode.types.GeneralCategory;
    const groups = [_]struct { name: []const u8, cats: []const Cat }{
        .{ .name = "L", .cats = &.{ .letter_uppercase, .letter_lowercase, .letter_titlecase, .letter_modifier, .letter_other } },
        .{ .name = "L&", .cats = &.{ .letter_uppercase, .letter_lowercase, .letter_titlecase } },
        .{ .name = "Lu", .cats = &.{.letter_uppercase} },
        .{ .name = "Ll", .cats = &.{.letter_lowercase} },
        .{ .name = "Lt", .cats = &.{.letter_titlecase} },
        .{ .name = "Lm", .cats = &.{.letter_modifier} },
        .{ .name = "Lo", .cats = &.{.letter_other} },
        .{ .name = "M", .cats = &.{ .mark_nonspacing, .mark_spacing_combining, .mark_enclosing } },
        .{ .name = "Mn", .cats = &.{.mark_nonspacing} },
        .{ .name = "Mc", .cats = &.{.mark_spacing_combining} },
        .{ .name = "Me", .cats = &.{.mark_enclosing} },
        .{ .name = "N", .cats = &.{ .number_decimal_digit, .number_letter, .number_other } },
        .{ .name = "Nd", .cats = &.{.number_decimal_digit} },
        .{ .name = "Nl", .cats = &.{.number_letter} },
        .{ .name = "No", .cats = &.{.number_other} },
        .{ .name = "P", .cats = &.{ .punctuation_connector, .punctuation_dash, .punctuation_open, .punctuation_close, .punctuation_initial_quote, .punctuation_final_quote, .punctuation_other } },
        .{ .name = "Pc", .cats = &.{.punctuation_connector} },
        .{ .name = "Pd", .cats = &.{.punctuation_dash} },
        .{ .name = "Ps", .cats = &.{.punctuation_open} },
        .{ .name = "Pe", .cats = &.{.punctuation_close} },
        .{ .name = "Pi", .cats = &.{.punctuation_initial_quote} },
        .{ .name = "Pf", .cats = &.{.punctuation_final_quote} },
        .{ .name = "Po", .cats = &.{.punctuation_other} },
        .{ .name = "S", .cats = &.{ .symbol_math, .symbol_currency, .symbol_modifier, .symbol_other } },
        .{ .name = "Sm", .cats = &.{.symbol_math} },
        .{ .name = "Sc", .cats = &.{.symbol_currency} },
        .{ .name = "Sk", .cats = &.{.symbol_modifier} },
        .{ .name = "So", .cats = &.{.symbol_other} },
        .{ .name = "Z", .cats = &.{ .separator_space, .separator_line, .separator_paragraph } },
        .{ .name = "Zs", .cats = &.{.separator_space} },
        .{ .name = "Zl", .cats = &.{.separator_line} },
        .{ .name = "Zp", .cats = &.{.separator_paragraph} },
        .{ .name = "C", .cats = &.{ .other_control, .other_format, .other_surrogate, .other_private_use, .other_not_assigned } },
        .{ .name = "Cc", .cats = &.{.other_control} },
        .{ .name = "Cf", .cats = &.{.other_format} },
        .{ .name = "Cs", .cats = &.{.other_surrogate} },
        .{ .name = "Co", .cats = &.{.other_private_use} },
        .{ .name = "Cn", .cats = &.{.other_not_assigned} },
    };
    if (std.mem.eql(u8, name, "Any")) return all_categories;
    for (groups) |entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            var mask: u32 = 0;
            for (entry.cats) |cat| mask |= @as(u32, 1) << @backingInt(cat);
            return mask;
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// Compiler
// ---------------------------------------------------------------------------

const Compiler = struct {
    allocator: Allocator,
    parser: *Parser,
    program: std.ArrayList(Inst) = .empty,
    slot_count: u32 = 0,

    fn add(c: *Compiler, inst: Inst) CompileError!void {
        if (c.program.items.len >= max_program) return c.parser.fail("regular expression is too large", 0);
        try c.program.append(c.allocator, inst);
    }

    fn here(c: *Compiler) u32 {
        return @intCast(c.program.items.len);
    }

    fn emit(c: *Compiler, index: u32) CompileError!void {
        const p = c.parser;
        switch (p.nodes.items[index]) {
            .empty => {},
            .char => |ch| try c.add(if (ch.fold) .{ .char_fold = fold(ch.cp) } else .{ .char = ch.cp }),
            .any => try c.add(.any),
            .class => |class| try c.add(.{ .class = class }),
            .assert => |assertion| try c.add(.{ .assert = assertion }),
            .group => |g| {
                if (g.index) |i| try c.add(.{ .save = 2 * i });
                try c.emit(g.child);
                if (g.index) |i| try c.add(.{ .save = 2 * i + 1 });
            },
            .concat => |list| for (p.lists.items[list.start..][0..list.len]) |child| try c.emit(child),
            .alternation => |list| {
                var jumps: std.ArrayList(u32) = .empty;
                defer jumps.deinit(c.allocator);
                const children = p.lists.items[list.start..][0..list.len];
                for (children, 0..) |child, i| {
                    if (i + 1 == children.len) {
                        try c.emit(child);
                        break;
                    }
                    const split = c.here();
                    try c.add(.{ .split = .{ split + 1, 0 } });
                    try c.emit(child);
                    try jumps.append(c.allocator, c.here());
                    try c.add(.{ .jump = 0 });
                    c.program.items[split].split[1] = c.here();
                }
                for (jumps.items) |jump| c.program.items[jump] = .{ .jump = c.here() };
            },
            .repeat => |r| {
                if (r.mode == .possessive) {
                    const atomic = c.here();
                    try c.add(.{ .atomic = 0 });
                    try c.emitRepeat(r.child, r.min, r.max, .greedy);
                    try c.add(.succeed);
                    c.program.items[atomic] = .{ .atomic = c.here() };
                } else try c.emitRepeat(r.child, r.min, r.max, r.mode);
            },
            .backref => |ref| {
                if (ref.group > p.capture_count) return p.fail("reference to non-existent subpattern", ref.offset);
                try c.add(.{ .backref = .{ .group = ref.group, .fold = ref.fold } });
            },
            .named_backref => |ref| {
                const name = p.textOf(ref.name);
                const target = for (p.names.items) |entry| {
                    if (std.mem.eql(u8, p.textOf(entry.name), name)) break entry.group;
                } else return p.fail("reference to non-existent subpattern", ref.offset);
                try c.add(.{ .backref = .{ .group = target, .fold = ref.fold } });
            },
            .look => |look| {
                var min: u32 = 0;
                var max: u32 = 0;
                if (look.behind) {
                    const w = c.width(look.child);
                    min = w.min;
                    max = w.max orelse return p.fail("lookbehind assertion is not fixed length", 0);
                }
                const at = c.here();
                try c.add(.{ .look = .{ .behind = look.behind, .negate = look.negate, .next = 0, .min = min, .max = max } });
                try c.emit(look.child);
                try c.add(.succeed);
                c.program.items[at].look.next = c.here();
            },
            .atomic => |child| {
                const at = c.here();
                try c.add(.{ .atomic = 0 });
                try c.emit(child);
                try c.add(.succeed);
                c.program.items[at] = .{ .atomic = c.here() };
            },
        }
    }

    fn emitRepeat(c: *Compiler, child: u32, min: u32, max: ?u32, mode: RepeatMode) CompileError!void {
        for (0..min) |_| try c.emit(child);
        const can_be_empty = c.width(child).min == 0;
        if (max) |m| {
            var exits: std.ArrayList(u32) = .empty;
            defer exits.deinit(c.allocator);
            for (min..m) |_| {
                try exits.append(c.allocator, c.here());
                try c.add(.{ .split = .{ 0, 0 } });
                try c.emit(child);
            }
            const end = c.here();
            for (exits.items) |split| {
                const body = split + 1;
                c.program.items[split] = .{ .split = if (mode == .lazy) .{ end, body } else .{ body, end } };
            }
            return;
        }
        const loop = c.here();
        try c.add(.{ .split = .{ 0, 0 } });
        const body = c.here();
        var slot: u32 = 0;
        if (can_be_empty) {
            slot = c.slot_count;
            c.slot_count += 1;
            try c.add(.{ .save = slot });
        }
        try c.emit(child);
        const tail = c.here();
        if (can_be_empty) try c.add(.{ .loop = .{ .slot = slot, .again = loop, .exit = 0 } }) else try c.add(.{ .jump = loop });
        const end = c.here();
        if (can_be_empty) c.program.items[tail].loop.exit = end;
        c.program.items[loop] = .{ .split = if (mode == .lazy) .{ end, body } else .{ body, end } };
    }

    const Width = struct { min: u32, max: ?u32 };

    /// Length range of what a node matches, in characters.
    fn width(c: *Compiler, index: u32) Width {
        const p = c.parser;
        return switch (p.nodes.items[index]) {
            .empty, .assert, .look => .{ .min = 0, .max = 0 },
            .char, .any, .class => .{ .min = 1, .max = 1 },
            .group => |g| c.width(g.child),
            .atomic => |child| c.width(child),
            .concat => |list| w: {
                var total: Width = .{ .min = 0, .max = 0 };
                for (p.lists.items[list.start..][0..list.len]) |child| {
                    const w = c.width(child);
                    total.min +|= w.min;
                    total.max = if (total.max != null and w.max != null) total.max.? +| w.max.? else null;
                }
                break :w total;
            },
            .alternation => |list| w: {
                var total: Width = .{ .min = std.math.maxInt(u32), .max = 0 };
                for (p.lists.items[list.start..][0..list.len]) |child| {
                    const w = c.width(child);
                    total.min = @min(total.min, w.min);
                    total.max = if (total.max != null and w.max != null) @max(total.max.?, w.max.?) else null;
                }
                break :w total;
            },
            .repeat => |r| w: {
                const w = c.width(r.child);
                const max: ?u32 = if (w.max == 0) 0 else if (w.max != null and r.max != null) w.max.? *| r.max.? else null;
                break :w .{ .min = w.min *| r.min, .max = max };
            },
            .backref, .named_backref => .{ .min = 0, .max = null },
        };
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectMatch(pattern: []const u8, options: Options, text: []const u8, expected: ?[]const u8) !void {
    var diagnostic: Diagnostic = .{};
    var re = compile(testing.allocator, pattern, options, &diagnostic) catch |err| {
        std.debug.print("pattern {s}: {s}\n", .{ pattern, diagnostic.message });
        return err;
    };
    defer re.deinit();
    if (try re.exec(text, 0, .{})) {
        const span = re.group(0).?;
        try testing.expectEqualStrings(expected orelse return error.TestUnexpectedMatch, text[span.start..span.end]);
    } else if (expected != null) return error.TestExpectedMatch;
}

fn expectError(pattern: []const u8, message: []const u8) !void {
    var diagnostic: Diagnostic = .{};
    try testing.expectError(error.InvalidPattern, compile(testing.allocator, pattern, .{}, &diagnostic));
    try testing.expectEqualStrings(message, diagnostic.message);
}

test "literals, classes and anchors" {
    try expectMatch("b.d", .{}, "abcde", "bcd");
    try expectMatch("^ab", .{}, "xab", null);
    try expectMatch("de$", .{}, "abcde", "de");
    try expectMatch("[a-c]+", .{}, "xxbcaz", "bca");
    try expectMatch("[^a-c]+", .{}, "abxyc", "xy");
    try expectMatch("[]a]+", .{}, "x]a]", "]a]");
    try expectMatch("[a-]+", .{}, "x-a-", "-a-");
    try expectMatch("\\d+\\.\\d+", .{}, "v 1.25", "1.25");
    try expectMatch("[[:alpha:]_]+", .{}, "1 foo_bar", "foo_bar");
    try expectMatch("\\bis\\b", .{}, "this is", "is");
    try expectMatch("\\x41\\x{42}", .{}, "zAB", "AB");
    try expectMatch("\\Qa.b\\E+", .{}, "aab a.bb", "a.bb");
    try expectMatch("a{2,3}", .{}, "aaaa", "aaa");
    try expectMatch("a{,2}", .{}, "a{,2}", "a{,2}");
    try expectMatch("\\p{Lu}+", .{}, "abcÇĞd", "ÇĞ");
    try expectMatch("é.", .{}, "café!", "é!");
}

test "quantifiers, groups and backreferences" {
    try expectMatch("a.*b", .{}, "a1b2b", "a1b2b");
    try expectMatch("a.*?b", .{}, "a1b2b", "a1b");
    try expectMatch("(ab|a)c", .{}, "abc", "abc");
    try expectMatch("(\\w+) \\1", .{}, "go go", "go go");
    try expectMatch("(?<w>x+)-\\k<w>", .{}, "xx-xx", "xx-xx");
    try expectMatch("a++a", .{}, "aaa", null);
    try expectMatch("(?>a+)b", .{}, "aab", "aab");
    try expectMatch("(a?)*b", .{}, "b", "b");
    try expectMatch("(?:a|)*b", .{}, "aab", "aab");
    try expectMatch("x(?=y)", .{}, "xz xy", "x");
    try expectMatch("x(?!y)", .{}, "xy xz", "x");
    try expectMatch("(?<=\\$)\\d+", .{}, "a1 $25", "25");
    try expectMatch("(?<!\\$)\\b\\d+", .{}, "$25 7", "7");
    try expectMatch("(a)|\\1b", .{}, "b", null);
}

test "caseless matching folds Unicode" {
    try expectMatch("straße", .{ .caseless = true }, "STRAßE", "STRAßE");
    try expectMatch("[a-z]+", .{ .caseless = true }, "12ABc", "ABc");
    try expectMatch("ğ", .{ .caseless = true }, "AĞA", "Ğ");
    try expectMatch("(?i)abc", .{}, "xABC", "ABC");
    try expectMatch("a(?i:b)c", .{}, "aBc aBC", "aBc");
    try expectMatch("(a)\\1", .{ .caseless = true }, "aA", "aA");
}

test "global matches follow QRegularExpression" {
    var diagnostic: Diagnostic = .{};
    var re = try compile(testing.allocator, "a*", .{}, &diagnostic);
    defer re.deinit();
    var it = re.globalMatch("baac");
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(testing.allocator);
    while (try it.next()) |span| try spans.append(testing.allocator, span);
    try testing.expectEqualSlices(Span, &.{
        .{ .start = 0, .end = 0 },
        .{ .start = 1, .end = 3 },
        .{ .start = 3, .end = 3 },
        .{ .start = 4, .end = 4 },
    }, spans.items);
}

test "syntax errors" {
    try expectError("(ab", "missing closing parenthesis");
    try expectError("ab)", "unmatched closing parenthesis");
    try expectError("*a", "quantifier does not follow a repeatable item");
    try expectError("a**", "quantifier does not follow a repeatable item");
    try expectError("[ab", "missing terminating ] for character class");
    try expectError("[z-a]", "range out of order in character class");
    try expectError("a{3,2}", "numbers out of order in {} quantifier");
    try expectError("(a)\\2", "reference to non-existent subpattern");
    try expectError("\\i", "unrecognized character follows \\");
    try expectError("(?<=a+)b", "lookbehind assertion is not fixed length");
    try expectError("ab\\", "\\ at end of pattern");
}

test "catastrophic patterns stop at the step limit" {
    var diagnostic: Diagnostic = .{};
    var re = try compile(testing.allocator, "(a*)*b", .{}, &diagnostic);
    defer re.deinit();
    try testing.expect(!try re.exec("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaac", 0, .{}));
}
