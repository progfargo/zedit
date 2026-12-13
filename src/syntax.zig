//! A lexer for Zig, C and C++. The editor draws colors from the language
//! server; this lexer tells where brackets, strings and comments are, for
//! bracket matching and automatic brackets and quotes.
//!
//! The categories and word lists follow LiteIDE's Kate syntax definitions
//! (liteeditor/kate/go.xml, c.xml, cpp.xml). LiteIDE has no Zig definition;
//! Zig is highlighted the way LiteIDE highlights Go, with Zig's own keyword
//! and primitive-type lists (from std.zig.tokenizer and std.zig.primitives).
//!
//! Highlighting works one line at a time. `State` carries constructs that
//! span lines (C block comments and backslash continuations); Zig has none.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Language = enum {
    plain,
    zig,
    c,
    cpp,

    pub fn name(language: Language) []const u8 {
        return switch (language) {
            .plain => "Text",
            .zig => "Zig",
            .c => "C",
            .cpp => "C++",
        };
    }

    /// Whether a line's highlighting can depend on earlier lines.
    pub fn hasMultilineState(language: Language) bool {
        return language == .c or language == .cpp;
    }
};

pub fn languageForPath(path: []const u8) Language {
    const extension = std.fs.path.extension(path);
    const table = [_]struct { []const u8, Language }{
        .{ ".zig", .zig }, .{ ".zon", .zig },
        .{ ".c", .c },     .{ ".h", .c },
        .{ ".cpp", .cpp }, .{ ".cc", .cpp },
        .{ ".cxx", .cpp }, .{ ".c++", .cpp },
        .{ ".hpp", .cpp }, .{ ".hh", .cpp },
        .{ ".hxx", .cpp }, .{ ".h++", .cpp },
        .{ ".inl", .cpp },
    };
    for (table) |entry| {
        if (std.ascii.eqlIgnoreCase(extension, entry[0])) return entry[1];
    }
    return .plain;
}

/// LiteIDE's style names, in the same terms as its color schemes.
pub const Category = enum {
    normal,
    keyword,
    data_type,
    /// A function or method named where it is used.
    function,
    predeclared,
    builtin_func,
    func_decl,
    decimal,
    base_n,
    float,
    char,
    string,
    placeholder,
    comment,
    todo,
    alert,
    symbol,
};

pub const State = enum(u8) {
    normal,
    block_comment,
    /// A `//` comment whose previous line ended with a backslash.
    line_comment_continued,
    /// A string literal whose previous line ended with a backslash.
    string_continued,
    /// A preprocessor directive whose previous line ended with a backslash.
    preprocessor_continued,
};

/// Position of a bracket in code (not in a string or comment), used for
/// brace matching.
pub const Bracket = struct {
    index: usize,
    char: u8,

    pub fn isOpen(bracket: Bracket) bool {
        return bracket.char == '(' or bracket.char == '[' or bracket.char == '{';
    }

    pub fn closes(open: u8, close: u8) bool {
        return (open == '(' and close == ')') or (open == '[' and close == ']') or (open == '{' and close == '}');
    }
};

pub const Span = struct {
    start: usize,
    end: usize,
    category: Category,
};

/// Appends the highlighted spans of `line` (bytes not covered are normal
/// text) and returns the state at the end of the line.
pub fn highlightLine(
    allocator: Allocator,
    language: Language,
    line: []const u8,
    state: State,
    spans: *std.ArrayList(Span),
) Allocator.Error!State {
    return lexLine(allocator, language, line, state, spans, null);
}

/// Like `highlightLine`, and also appends the brackets of the line.
pub fn lexLine(
    allocator: Allocator,
    language: Language,
    line: []const u8,
    state: State,
    spans: *std.ArrayList(Span),
    brackets: ?*std.ArrayList(Bracket),
) Allocator.Error!State {
    var lexer: Lexer = .{ .allocator = allocator, .line = line, .spans = spans, .brackets = brackets };
    return switch (language) {
        .plain => .normal,
        .zig => blk: {
            try lexer.lexZig();
            break :blk .normal;
        },
        .c, .cpp => lexer.lexC(language == .cpp, state),
    };
}

const Lexer = struct {
    allocator: Allocator,
    line: []const u8,
    spans: *std.ArrayList(Span),
    brackets: ?*std.ArrayList(Bracket),
    i: usize = 0,

    fn bracket(self: *Lexer) Allocator.Error!void {
        const list = self.brackets orelse return;
        const ch = self.line[self.i];
        if (std.mem.indexOfScalar(u8, "()[]{}", ch) == null) return;
        try list.append(self.allocator, .{ .index = self.i, .char = ch });
    }

    fn add(self: *Lexer, start: usize, end: usize, category: Category) Allocator.Error!void {
        if (end <= start or category == .normal) return;
        try self.spans.append(self.allocator, .{ .start = start, .end = end, .category = category });
    }

    fn peek(self: *Lexer, offset: usize) u8 {
        const index = self.i + offset;
        return if (index < self.line.len) self.line[index] else 0;
    }

    fn startsWith(self: *Lexer, text: []const u8) bool {
        return std.mem.startsWith(u8, self.line[self.i..], text);
    }

    // -----------------------------------------------------------------------
    // Zig
    // -----------------------------------------------------------------------

    fn lexZig(self: *Lexer) Allocator.Error!void {
        const line = self.line;
        var after_fn = false;
        while (self.i < line.len) {
            const c = line[self.i];
            const start = self.i;

            if (c == ' ' or c == '\t') {
                self.i += 1;
                continue;
            }
            if (self.startsWith("//")) {
                try self.comment(self.line.len, &go_todo_words, .todo);
                return;
            }
            if (self.startsWith("\\\\")) {
                try self.add(start, line.len, .string);
                return;
            }
            if (c == '"') {
                try self.zigString();
                after_fn = false;
                continue;
            }
            if (c == '\'') {
                try self.charLiteral();
                after_fn = false;
                continue;
            }
            if (c == '@') {
                if (self.peek(1) == '"') {
                    // @"identifier": an identifier, not a builtin.
                    self.i += 2;
                    while (self.i < line.len) {
                        const ch = line[self.i];
                        if (ch == '\\') {
                            self.i = escapeEnd(line, self.i);
                            continue;
                        }
                        self.i += 1;
                        if (ch == '"') break;
                    }
                    if (after_fn) try self.add(start, self.i, .func_decl);
                    after_fn = false;
                    continue;
                }
                if (isIdentStart(self.peek(1))) {
                    self.i += 1;
                    while (self.i < line.len and isIdentChar(line[self.i])) self.i += 1;
                    try self.add(start, self.i, .builtin_func);
                    after_fn = false;
                    continue;
                }
            }
            if (std.ascii.isDigit(c)) {
                try self.number(.zig);
                after_fn = false;
                continue;
            }
            if (isIdentStart(c)) {
                while (self.i < line.len and isIdentChar(line[self.i])) self.i += 1;
                const word = line[start..self.i];
                if (after_fn) {
                    try self.add(start, self.i, .func_decl);
                    after_fn = false;
                } else if (zig_keywords.has(word)) {
                    try self.add(start, self.i, .keyword);
                    after_fn = std.mem.eql(u8, word, "fn");
                } else if (zig_predeclared.has(word)) {
                    try self.add(start, self.i, .predeclared);
                } else if (isZigPrimitiveType(word)) {
                    try self.add(start, self.i, .data_type);
                }
                continue;
            }
            if (std.mem.indexOfScalar(u8, zig_symbols, c) != null) {
                try self.add(start, start + 1, .symbol);
                try self.bracket();
                after_fn = false;
                self.i += 1;
                continue;
            }
            // Anything else (including non-ASCII bytes) is normal text.
            self.i += 1;
            after_fn = false;
        }
    }

    // -----------------------------------------------------------------------
    // C and C++
    // -----------------------------------------------------------------------

    fn lexC(self: *Lexer, cpp: bool, state: State) Allocator.Error!State {
        const line = self.line;
        var in_preprocessor = false;

        switch (state) {
            .normal => {},
            .block_comment => {
                if (try self.blockComment(0)) |end_state| return end_state;
            },
            .line_comment_continued => {
                try self.comment(line.len, &alert_words, .alert);
                return if (endsWithBackslash(line)) .line_comment_continued else .normal;
            },
            .string_continued => {
                if (try self.cStringRest(self.i)) return .string_continued;
            },
            .preprocessor_continued => in_preprocessor = true,
        }

        // A line whose first non-blank character is '#' is a preprocessor
        // directive. LiteIDE styles directives as plain text (dsOthers has
        // no scheme entry), with comments still highlighted.
        if (!in_preprocessor) {
            var j = self.i;
            while (j < line.len and (line[j] == ' ' or line[j] == '\t')) j += 1;
            in_preprocessor = j < line.len and line[j] == '#';
        }

        while (self.i < line.len) {
            const ch = line[self.i];
            const start = self.i;

            if (self.startsWith("//")) {
                try self.comment(line.len, &alert_words, .alert);
                return if (endsWithBackslash(line)) .line_comment_continued else .normal;
            }
            if (self.startsWith("/*")) {
                self.i += 2;
                if (try self.blockComment(start)) |end_state| return end_state;
                continue;
            }
            if (in_preprocessor) {
                self.i += 1;
                continue;
            }
            if (ch == '"') {
                self.i += 1;
                if (try self.cStringRest(start)) return .string_continued;
                continue;
            }
            if (ch == '\'') {
                try self.charLiteral();
                continue;
            }
            if (std.ascii.isDigit(ch) or (ch == '.' and std.ascii.isDigit(self.peek(1)))) {
                try self.number(.c);
                continue;
            }
            if (isIdentStart(ch)) {
                while (self.i < line.len and isIdentChar(line[self.i])) self.i += 1;
                const word = line[start..self.i];
                const keywords = if (cpp) &cpp_keywords else &c_keywords;
                const types = if (cpp) &cpp_types else &c_types;
                if (keywords.has(word) or (cpp and cpp_extensions.has(word))) {
                    try self.add(start, self.i, .keyword);
                } else if (types.has(word)) {
                    try self.add(start, self.i, .data_type);
                }
                continue;
            }
            // LiteIDE's C definitions style symbols as normal text.
            try self.bracket();
            self.i += 1;
        }

        if (in_preprocessor and endsWithBackslash(line)) return .preprocessor_continued;
        return .normal;
    }

    /// Highlights a block comment that starts at `from` (the opening "/*",
    /// or the start of a line inside the comment), looking for "*/" from
    /// `self.i`. Returns the state to end the line with if the comment does
    /// not close on this line.
    fn blockComment(self: *Lexer, from: usize) Allocator.Error!?State {
        const end = if (std.mem.indexOf(u8, self.line[self.i..], "*/")) |offset| self.i + offset + 2 else null;
        self.i = from;
        try self.comment(end orelse self.line.len, &alert_words, .alert);
        return if (end == null) .block_comment else null;
    }

    /// Highlights a C string from `self.i` (just after the opening quote or at
    /// the start of a continued line). Returns true if it continues onto the
    /// next line.
    fn cStringRest(self: *Lexer, start: usize) Allocator.Error!bool {
        const line = self.line;
        var span_start = start;
        while (self.i < line.len) {
            const ch = line[self.i];
            if (ch == '\\') {
                if (self.i + 1 >= line.len) {
                    try self.add(span_start, line.len, .string);
                    self.i = line.len;
                    return true;
                }
                try self.add(span_start, self.i, .string);
                const escape_end = escapeEnd(line, self.i);
                try self.add(self.i, escape_end, .char);
                self.i = escape_end;
                span_start = self.i;
                continue;
            }
            self.i += 1;
            if (ch == '"') break;
        }
        try self.add(span_start, self.i, .string);
        return false;
    }

    // -----------------------------------------------------------------------
    // Shared pieces
    // -----------------------------------------------------------------------

    /// A comment from `self.i` to `end`, with alert words in their own style.
    fn comment(self: *Lexer, end: usize, words: []const []const u8, word_category: Category) Allocator.Error!void {
        var span_start = self.i;
        var j = self.i;
        while (j < end) {
            if (isWordChar(self.line[j]) and (j == 0 or !isWordChar(self.line[j - 1]))) {
                var word_end = j;
                while (word_end < end and isWordChar(self.line[word_end])) word_end += 1;
                const word = self.line[j..word_end];
                if (matchesWord(word, words)) {
                    try self.add(span_start, j, .comment);
                    try self.add(j, word_end, word_category);
                    span_start = word_end;
                }
                j = word_end;
                continue;
            }
            j += 1;
        }
        try self.add(span_start, end, .comment);
        self.i = end;
    }

    /// A Zig string starting at the quote. Escapes are styled as characters
    /// and std.fmt placeholders ("{d}", "{s}", "{}") as placeholders, the way
    /// LiteIDE styles Go's "String Char" and "String Fmt".
    fn zigString(self: *Lexer) Allocator.Error!void {
        const line = self.line;
        var span_start = self.i;
        self.i += 1;
        while (self.i < line.len) {
            const ch = line[self.i];
            if (ch == '\\') {
                try self.add(span_start, self.i, .string);
                const escape_end = escapeEnd(line, self.i);
                try self.add(self.i, escape_end, .char);
                self.i = escape_end;
                span_start = self.i;
                continue;
            }
            if (ch == '{' or ch == '}') {
                if (self.peek(1) == ch) {
                    // "{{" and "}}" are escaped braces.
                    try self.add(span_start, self.i, .string);
                    try self.add(self.i, self.i + 2, .char);
                    self.i += 2;
                    span_start = self.i;
                    continue;
                }
                if (ch == '{') {
                    if (std.mem.indexOfAny(u8, line[self.i..], "}\"")) |offset| {
                        if (line[self.i + offset] == '}') {
                            try self.add(span_start, self.i, .string);
                            try self.add(self.i, self.i + offset + 1, .placeholder);
                            self.i += offset + 1;
                            span_start = self.i;
                            continue;
                        }
                    }
                }
            }
            self.i += 1;
            if (ch == '"') break;
        }
        try self.add(span_start, self.i, .string);
    }

    fn charLiteral(self: *Lexer) Allocator.Error!void {
        const line = self.line;
        const start = self.i;
        self.i += 1;
        while (self.i < line.len) {
            if (line[self.i] == '\\') {
                self.i = escapeEnd(line, self.i);
                continue;
            }
            self.i += 1;
            if (line[self.i - 1] == '\'') break;
        }
        try self.add(start, self.i, .char);
    }

    const NumberSyntax = enum { zig, c };

    fn number(self: *Lexer, syntax: NumberSyntax) Allocator.Error!void {
        const line = self.line;
        const start = self.i;
        var category: Category = .decimal;
        var is_hex = false;

        if (line[start] == '0' and start + 1 < line.len) {
            switch (line[start + 1]) {
                'x', 'X' => {
                    category = .base_n;
                    is_hex = true;
                    self.i += 2;
                },
                'o', 'O', 'b', 'B' => if (syntax == .zig) {
                    category = .base_n;
                    self.i += 2;
                },
                '0'...'9' => if (syntax == .c) {
                    category = .base_n; // octal
                },
                else => {},
            }
        }

        while (self.i < line.len) {
            const ch = line[self.i];
            const exponent = if (is_hex) (ch == 'p' or ch == 'P') else (ch == 'e' or ch == 'E');
            if (exponent) {
                category = .float;
                self.i += 1;
                if (self.i < line.len and (line[self.i] == '+' or line[self.i] == '-')) self.i += 1;
                continue;
            }
            if (ch == '.') {
                // "1..2" is a range, and "1.foo" is a field access.
                if (self.peek(1) == '.' or (syntax == .zig and !std.ascii.isHex(self.peek(1)))) break;
                category = .float;
                self.i += 1;
                continue;
            }
            if (std.ascii.isAlphanumeric(ch) or ch == '_' or (syntax == .c and ch == '\'')) {
                self.i += 1;
                continue;
            }
            break;
        }
        if (category == .base_n and !is_hex and syntax == .c and line[start] == '0') {
            // "0.5" or "0e3" is a float, not octal.
            if (std.mem.indexOfAny(u8, line[start..self.i], ".eE") != null) category = .float;
        }
        try self.add(start, self.i, category);
    }
};

/// End of the escape sequence starting at the backslash at `i`.
fn escapeEnd(line: []const u8, i: usize) usize {
    if (i + 1 >= line.len) return line.len;
    var end = i + 2;
    switch (line[i + 1]) {
        'x' => {
            while (end < line.len and end < i + 4 and std.ascii.isHex(line[end])) end += 1;
        },
        'u' => {
            if (end < line.len and line[end] == '{') {
                if (std.mem.indexOfScalarPos(u8, line, end, '}')) |close| return close + 1;
            }
            while (end < line.len and end < i + 6 and std.ascii.isHex(line[end])) end += 1;
        },
        'U' => {
            while (end < line.len and end < i + 10 and std.ascii.isHex(line[end])) end += 1;
        },
        '0'...'7' => {
            while (end < line.len and end < i + 4 and line[end] >= '0' and line[end] <= '7') end += 1;
        },
        else => {},
    }
    return end;
}

fn endsWithBackslash(line: []const u8) bool {
    return line.len > 0 and line[line.len - 1] == '\\';
}

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '#';
}

fn matchesWord(word: []const u8, words: []const []const u8) bool {
    for (words) |candidate| {
        // LiteIDE matches TODO case-insensitively and the others exactly.
        if (std.mem.eql(u8, candidate, "TODO")) {
            if (std.ascii.eqlIgnoreCase(word, candidate)) return true;
        } else if (std.mem.eql(u8, word, candidate)) {
            return true;
        }
    }
    return false;
}

/// iN and uN for any bit width, plus the named primitives.
fn isZigPrimitiveType(word: []const u8) bool {
    if (zig_types.has(word)) return true;
    if (word.len < 2 or (word[0] != 'i' and word[0] != 'u')) return false;
    if (word[1] == '0' and word.len > 2) return false;
    for (word[1..]) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

const zig_symbols = ":!%&()+,-/.*<=>?[]{}|~^;";

// From std.zig.tokenizer (Zig 0.17).
const zig_keywords: std.StaticStringMap(void) = .initComptime(.{
    .{"addrspace"}, .{"align"},     .{"allowzero"},   .{"and"},      .{"anyframe"},
    .{"anytype"},   .{"asm"},       .{"break"},       .{"callconv"}, .{"catch"},
    .{"comptime"},  .{"const"},     .{"continue"},    .{"defer"},    .{"else"},
    .{"enum"},      .{"errdefer"},  .{"error"},       .{"export"},   .{"extern"},
    .{"fn"},        .{"for"},       .{"if"},          .{"inline"},   .{"noalias"},
    .{"noinline"},  .{"nosuspend"}, .{"opaque"},      .{"or"},       .{"orelse"},
    .{"packed"},    .{"pub"},       .{"resume"},      .{"return"},   .{"linksection"},
    .{"struct"},    .{"suspend"},   .{"switch"},      .{"test"},     .{"threadlocal"},
    .{"try"},       .{"union"},     .{"unreachable"}, .{"var"},      .{"volatile"},
    .{"while"},
});

// The value-like names from std.zig.primitives (Go's "predeclared").
const zig_predeclared: std.StaticStringMap(void) = .initComptime(.{
    .{"true"}, .{"false"}, .{"null"}, .{"undefined"},
});

// The type names from std.zig.primitives.
const zig_types: std.StaticStringMap(void) = .initComptime(.{
    .{"anyerror"},     .{"anyframe"},     .{"anyopaque"},   .{"bool"},     .{"c_int"},
    .{"c_long"},       .{"c_longdouble"}, .{"c_longlong"},  .{"c_char"},   .{"c_short"},
    .{"c_uint"},       .{"c_ulong"},      .{"c_ulonglong"}, .{"c_ushort"}, .{"comptime_float"},
    .{"comptime_int"}, .{"f128"},         .{"f16"},         .{"f32"},      .{"f64"},
    .{"f80"},          .{"isize"},        .{"noreturn"},    .{"type"},     .{"usize"},
    .{"void"},
});

// LiteIDE go.xml TODO rules.
const go_todo_words = [_][]const u8{ "TODO", "BUG", "NOTE", "SECBUG", "FIXME" };

// LiteIDE alert.xml, used by c.xml and cpp.xml.
const alert_words = [_][]const u8{
    "ALERT",  "ATTENTION", "DANGER",  "HACK",    "SECURITY", "BUG",    "FIXME", "DEPRECATED",
    "TASK",   "TODO",      "TBD",     "WARNING", "CAUTION",  "NOLINT", "###",   "NOTE",
    "NOTICE", "TEST",      "TESTING",
};

// LiteIDE c.xml.
const c_keywords: std.StaticStringMap(void) = .initComptime(.{
    .{"break"},  .{"case"},   .{"continue"}, .{"default"}, .{"do"},      .{"else"},
    .{"enum"},   .{"extern"}, .{"for"},      .{"goto"},    .{"if"},      .{"inline"},
    .{"return"}, .{"sizeof"}, .{"struct"},   .{"switch"},  .{"typedef"}, .{"union"},
    .{"while"},
});

const c_types: std.StaticStringMap(void) = .initComptime(.{
    .{"auto"},       .{"char"},     .{"const"},    .{"double"},   .{"float"},    .{"int"},
    .{"long"},       .{"register"}, .{"restrict"}, .{"short"},    .{"signed"},   .{"static"},
    .{"unsigned"},   .{"void"},     .{"volatile"}, .{"int8_t"},   .{"int16_t"},  .{"int32_t"},
    .{"int64_t"},    .{"uint8_t"},  .{"uint16_t"}, .{"uint32_t"}, .{"uint64_t"}, .{"wchar_t"},
    .{"_Imaginary"}, .{"_Complex"}, .{"_Bool"},
});

// LiteIDE cpp.xml.
const cpp_keywords: std.StaticStringMap(void) = .initComptime(.{
    .{"asm"},          .{"break"},      .{"case"},        .{"catch"},        .{"class"},
    .{"const_cast"},   .{"continue"},   .{"default"},     .{"delete"},       .{"do"},
    .{"dynamic_cast"}, .{"else"},       .{"enum"},        .{"explicit"},     .{"export"},
    .{"extern"},       .{"false"},      .{"friend"},      .{"for"},          .{"goto"},
    .{"if"},           .{"inline"},     .{"namespace"},   .{"new"},          .{"operator"},
    .{"private"},      .{"protected"},  .{"public"},      .{"qobject_cast"}, .{"reinterpret_cast"},
    .{"return"},       .{"sizeof"},     .{"static_cast"}, .{"struct"},       .{"switch"},
    .{"template"},     .{"this"},       .{"throw"},       .{"true"},         .{"try"},
    .{"typedef"},      .{"typeid"},     .{"type_info"},   .{"typename"},     .{"union"},
    .{"using"},        .{"virtual"},    .{"while"},       .{"and"},          .{"and_eq"},
    .{"bad_cast"},     .{"bad_typeid"}, .{"bitand"},      .{"bitor"},        .{"compl"},
    .{"not"},          .{"not_eq"},     .{"or"},          .{"or_eq"},        .{"xor"},
    .{"xor_eq"},
});

const cpp_extensions: std.StaticStringMap(void) = .initComptime(.{
    .{"K_DCOP"},             .{"Q_ARG"},                         .{"Q_ASSERT"},          .{"Q_ASSERT_X"},       .{"Q_CHECK_PTR"},
    .{"Q_CLASSINFO"},        .{"Q_CLEANUP_RESOURCE"},            .{"Q_D"},               .{"Q_DECLARE_FLAGS"},  .{"Q_DECLARE_INTERFACE"},
    .{"Q_DECLARE_METATYPE"}, .{"Q_DECLARE_OPERATORS_FOR_FLAGS"}, .{"Q_DECLARE_PRIVATE"}, .{"Q_DECLARE_PUBLIC"}, .{"Q_DECLARE_SHARED"},
    .{"Q_DECLARE_TYPEINFO"}, .{"Q_DISABLE_COPY"},                .{"Q_ENUMS"},           .{"Q_EXPORT"},         .{"Q_FLAGS"},
    .{"Q_FOREACH"},          .{"Q_FOREVER"},                     .{"Q_GADGET"},          .{"Q_GLOBAL_STATIC"},  .{"Q_GLOBAL_STATIC_WITH_ARGS"},
    .{"Q_INIT_RESOURCE"},    .{"Q_INTERFACES"},                  .{"Q_INVOKABLE"},       .{"Q_NOREPLY"},        .{"Q_OBJECT"},
    .{"Q_OVERRIDE"},         .{"Q_PRIVATE_SLOT"},                .{"Q_PROPERTY"},        .{"Q_Q"},              .{"Q_RETURN_ARG"},
    .{"Q_SCRIPTABLE"},       .{"Q_SETS"},                        .{"Q_SIGNALS"},         .{"Q_SLOTS"},          .{"Q_UNUSED"},
    .{"SIGNAL"},             .{"SLOT"},                          .{"TRUE"},              .{"FALSE"},            .{"connect"},
    .{"disconnect"},         .{"emit"},                          .{"signals"},           .{"slots"},            .{"foreach"},
    .{"forever"},            .{"qint8"},                         .{"qint16"},            .{"qint32"},           .{"qint64"},
    .{"qlonglong"},          .{"qptrdiff"},                      .{"qreal"},             .{"quint8"},           .{"quint16"},
    .{"quint32"},            .{"quint64"},                       .{"quintptr"},          .{"qulonglong"},
});

const cpp_types: std.StaticStringMap(void) = .initComptime(.{
    .{"auto"},     .{"bool"},     .{"char"},    .{"const"},    .{"double"},  .{"float"},
    .{"int"},      .{"long"},     .{"mutable"}, .{"register"}, .{"short"},   .{"signed"},
    .{"static"},   .{"unsigned"}, .{"void"},    .{"volatile"}, .{"uchar"},   .{"uint"},
    .{"int8_t"},   .{"int16_t"},  .{"int32_t"}, .{"int64_t"},  .{"uint8_t"}, .{"uint16_t"},
    .{"uint32_t"}, .{"uint64_t"}, .{"wchar_t"},
});

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Renders spans as "text=category" pairs for compact assertions.
fn describe(language: Language, line: []const u8, state: State) ![]u8 {
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(testing.allocator);
    _ = try highlightLine(testing.allocator, language, line, state, &spans);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    for (spans.items) |span| {
        try out.print(testing.allocator, "[{s}={t}]", .{ line[span.start..span.end], span.category });
    }
    return out.toOwnedSlice(testing.allocator);
}

fn expectSpans(language: Language, line: []const u8, expected: []const u8) !void {
    const actual = try describe(language, line, .normal);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "zig: keywords, types, builtins, function names, symbols" {
    try expectSpans(.zig, "pub fn main() !u8 {", "[pub=keyword][fn=keyword][main=func_decl][(=symbol][)=symbol][!=symbol][u8=data_type][{=symbol]");
    try expectSpans(.zig, "const std = @import(\"std\");", "[const=keyword][==symbol][@import=builtin_func][(=symbol][\"std\"=string][)=symbol][;=symbol]");
    try expectSpans(.zig, "x = null orelse i129;", "[==symbol][null=predeclared][orelse=keyword][i129=data_type][;=symbol]");
}

test "zig: numbers" {
    try expectSpans(.zig, "0x1F 0o17 0b10 1_000 1.5 2e10 0x1p3", "[0x1F=base_n][0o17=base_n][0b10=base_n][1_000=decimal][1.5=float][2e10=float][0x1p3=float]");
    try expectSpans(.zig, "a[0..2]", "[[=symbol][0=decimal][.=symbol][.=symbol][2=decimal][]=symbol]");
}

test "zig: strings, escapes, placeholders, chars, comments" {
    try expectSpans(.zig, "\"a\\n{d}{{\"", "[\"a=string][\\n=char][{d}=placeholder][{{=char][\"=string]");
    try expectSpans(.zig, "'\\''", "['\\''=char]");
    try expectSpans(.zig, "\\\\ multi line", "[\\\\ multi line=string]");
    try expectSpans(.zig, "x; // TODO: fix", "[;=symbol][// =comment][TODO=todo][: fix=comment]");
}

test "zig: @\"quoted\" identifiers are not builtins" {
    try expectSpans(.zig, "@\"x y\" = 1", "[==symbol][1=decimal]");
}

test "c: keywords, types, numbers, strings, preprocessor" {
    try expectSpans(.c, "static int x = 0x10 + 017 + 1.5f;", "[static=data_type][int=data_type][0x10=base_n][017=base_n][1.5f=float]");
    try expectSpans(.c, "#include <stdio.h> // io", "[// io=comment]");
    try expectSpans(.c, "a /* b */ c", "[/* b */=comment]");
    try expectSpans(.c, "a /*/ b", "[/*/ b=comment]");
    try expectSpans(.c, "char *s = \"a\\tb\";", "[char=data_type][\"a=string][\\t=char][b\"=string]");
}

test "c: block comments carry over lines" {
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(testing.allocator);
    const s1 = try highlightLine(testing.allocator, .c, "int a; /* start", .normal, &spans);
    try testing.expectEqual(State.block_comment, s1);
    spans.clearRetainingCapacity();
    const s2 = try highlightLine(testing.allocator, .c, "still FIXME */ return 0;", s1, &spans);
    try testing.expectEqual(State.normal, s2);
    const described = try describe(.c, "still FIXME */ return 0;", .block_comment);
    defer testing.allocator.free(described);
    try testing.expectEqualStrings("[still =comment][FIXME=alert][ */=comment][return=keyword][0=decimal]", described);
}

test "c++ keywords" {
    try expectSpans(.cpp, "class A : public B {};", "[class=keyword][public=keyword]");
}

test "brackets outside strings and comments" {
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(testing.allocator);
    var brackets: std.ArrayList(Bracket) = .empty;
    defer brackets.deinit(testing.allocator);
    _ = try lexLine(testing.allocator, .zig, "f(\"(\", '[') { // }", .normal, &spans, &brackets);
    try testing.expectEqual(3, brackets.items.len);
    try testing.expectEqual(@as(u8, '('), brackets.items[0].char);
    try testing.expectEqual(@as(u8, ')'), brackets.items[1].char);
    try testing.expectEqual(@as(usize, 12), brackets.items[2].index);
}

test "language detection" {
    try testing.expectEqual(Language.zig, languageForPath("src/main.zig"));
    try testing.expectEqual(Language.zig, languageForPath("build.zig.zon"));
    try testing.expectEqual(Language.c, languageForPath("x/y.H"));
    try testing.expectEqual(Language.cpp, languageForPath("a.cpp"));
    try testing.expectEqual(Language.plain, languageForPath("Makefile"));
}
