//! LiteIDE's color schemes (liteeditor/color/*.xml), kept as JSON with the
//! same style names and attributes:
//!
//!     {"name": "One Dark", "comment": "...", "styles": {
//!         "Text": {"foreground": "#B9B9B9", "background": "#282C34"},
//!         "Keyword": {"foreground": "#C678DD", "bold": true}, ...}}
//!
//! The schemes are built in; Options > Color Style picks one, as LiteIDE's
//! "Color Style" list does, and Edit opens it in the editor. A scheme is
//! edited as a copy in `<config>/zedit/themes/<id>.json`, which then takes
//! the place of the built-in one; a file there with another name is a
//! scheme of its own.
//!
//! The styles are applied as LiteEditor::loadColorStyleScheme and
//! HighlighterManager::setColorStyle apply them. They need 24-bit color;
//! other terminals keep zedit's 16-color or plain palette.

const std = @import("std");
const vaxis = @import("vaxis");
const Theme = @import("theme.zig").Theme;
const Category = @import("syntax.zig").Category;
const Allocator = std.mem.Allocator;
const Style = vaxis.Style;
const Color = vaxis.Color;

/// zedit's own scheme: LiteIDE's default hues for any terminal background.
pub const default_id = "terminal";

pub const Bundled = struct { id: []const u8, json: []const u8 };

pub const bundled = [_]Bundled{
    .{ .id = "carbon", .json = @embedFile("themes/carbon.json") },
    .{ .id = "clearday", .json = @embedFile("themes/clearday.json") },
    .{ .id = "cobalt black", .json = @embedFile("themes/cobalt black.json") },
    .{ .id = "cobalt blue", .json = @embedFile("themes/cobalt blue.json") },
    .{ .id = "dark", .json = @embedFile("themes/dark.json") },
    .{ .id = "dark-blue", .json = @embedFile("themes/dark-blue.json") },
    .{ .id = "dark-gray", .json = @embedFile("themes/dark-gray.json") },
    .{ .id = "darktango", .json = @embedFile("themes/darktango.json") },
    .{ .id = "darkvim", .json = @embedFile("themes/darkvim.json") },
    .{ .id = "default", .json = @embedFile("themes/default.json") },
    .{ .id = "default-func", .json = @embedFile("themes/default-func.json") },
    .{ .id = "detroit-future", .json = @embedFile("themes/detroit-future.json") },
    .{ .id = "evilworks", .json = @embedFile("themes/evilworks.json") },
    .{ .id = "gist-github", .json = @embedFile("themes/gist-github.json") },
    .{ .id = "highcontrastdark", .json = @embedFile("themes/highcontrastdark.json") },
    .{ .id = "one-dark", .json = @embedFile("themes/one-dark.json") },
    .{ .id = "railscast", .json = @embedFile("themes/railscast.json") },
    .{ .id = "solarized-dark", .json = @embedFile("themes/solarized-dark.json") },
    .{ .id = "solarized-light", .json = @embedFile("themes/solarized-light.json") },
    .{ .id = "solarsooty", .json = @embedFile("themes/solarsooty.json") },
    .{ .id = "sublime", .json = @embedFile("themes/sublime.json") },
    .{ .id = "sublime-bold", .json = @embedFile("themes/sublime-bold.json") },
    .{ .id = "terminal", .json = @embedFile("themes/terminal.json") },
    .{ .id = "visualstudio", .json = @embedFile("themes/visualstudio.json") },
};

/// One `<style>` element.
pub const Spec = struct {
    foreground: ?[]const u8 = null,
    background: ?[]const u8 = null,
    bold: ?bool = null,
    italic: ?bool = null,
};

/// A scheme file.
pub const File = struct {
    name: []const u8 = "",
    comment: ?[]const u8 = null,
    styles: std.json.ArrayHashMap(Spec) = .{},

    fn get(file: File, style: []const u8) ?Spec {
        return file.styles.map.get(style);
    }
};

pub fn parse(allocator: Allocator, bytes: []const u8) !std.json.Parsed(File) {
    return std.json.parseFromSlice(File, allocator, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

pub fn findBundled(id: []const u8) ?[]const u8 {
    for (bundled) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry.json;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Colors (QColor::setNamedColor)
// ---------------------------------------------------------------------------

pub const Rgb = [3]u8;

/// "#RGB", "#RRGGBB", "#AARRGGBB" (the alpha is ignored), "#RRRGGGBBB",
/// "#RRRRGGGGBBBB" or an SVG color name, ignoring case; null for anything
/// else, which Qt takes as an invalid color, and for "transparent".
pub fn parseColor(text: []const u8) ?Rgb {
    if (text.len > 0 and text[0] == '#') {
        const digits = text[1..];
        for (digits) |c| if (!std.ascii.isHex(c)) return null;
        switch (digits.len) {
            3 => return .{ hexDigit(digits[0]) * 17, hexDigit(digits[1]) * 17, hexDigit(digits[2]) * 17 },
            6 => return hexRgb(digits),
            8 => return hexRgb(digits[2..]),
            9, 12 => {
                // Each channel's most significant byte.
                const n = digits.len / 3;
                var rgb: Rgb = undefined;
                for (&rgb, 0..) |*channel, i| {
                    const value = std.fmt.parseInt(u16, digits[i * n .. (i + 1) * n], 16) catch return null;
                    channel.* = @intCast(if (n == 3) value >> 4 else value >> 8);
                }
                return rgb;
            },
            else => return null,
        }
    }
    for (svg_colors) |entry| {
        if (std.ascii.eqlIgnoreCase(entry[0], text)) {
            const value: u24 = entry[1];
            return .{ @truncate(value >> 16), @truncate(value >> 8), @truncate(value) };
        }
    }
    return null;
}

fn hexDigit(c: u8) u8 {
    return std.fmt.charToDigit(c, 16) catch unreachable;
}

fn hexRgb(digits: []const u8) Rgb {
    return .{
        hexDigit(digits[0]) * 16 + hexDigit(digits[1]),
        hexDigit(digits[2]) * 16 + hexDigit(digits[3]),
        hexDigit(digits[4]) * 16 + hexDigit(digits[5]),
    };
}

fn color(text: ?[]const u8) ?Color {
    const rgb = parseColor(text orelse return null) orelse return null;
    return .{ .rgb = rgb };
}

/// The SVG color keywords QColor knows.
const svg_colors = [_]struct { []const u8, u24 }{
    .{ "aliceblue", 0xf0f8ff },
    .{ "antiquewhite", 0xfaebd7 },
    .{ "aqua", 0x00ffff },
    .{ "aquamarine", 0x7fffd4 },
    .{ "azure", 0xf0ffff },
    .{ "beige", 0xf5f5dc },
    .{ "bisque", 0xffe4c4 },
    .{ "black", 0x000000 },
    .{ "blanchedalmond", 0xffebcd },
    .{ "blue", 0x0000ff },
    .{ "blueviolet", 0x8a2be2 },
    .{ "brown", 0xa52a2a },
    .{ "burlywood", 0xdeb887 },
    .{ "cadetblue", 0x5f9ea0 },
    .{ "chartreuse", 0x7fff00 },
    .{ "chocolate", 0xd2691e },
    .{ "coral", 0xff7f50 },
    .{ "cornflowerblue", 0x6495ed },
    .{ "cornsilk", 0xfff8dc },
    .{ "crimson", 0xdc143c },
    .{ "cyan", 0x00ffff },
    .{ "darkblue", 0x00008b },
    .{ "darkcyan", 0x008b8b },
    .{ "darkgoldenrod", 0xb8860b },
    .{ "darkgray", 0xa9a9a9 },
    .{ "darkgreen", 0x006400 },
    .{ "darkgrey", 0xa9a9a9 },
    .{ "darkkhaki", 0xbdb76b },
    .{ "darkmagenta", 0x8b008b },
    .{ "darkolivegreen", 0x556b2f },
    .{ "darkorange", 0xff8c00 },
    .{ "darkorchid", 0x9932cc },
    .{ "darkred", 0x8b0000 },
    .{ "darksalmon", 0xe9967a },
    .{ "darkseagreen", 0x8fbc8f },
    .{ "darkslateblue", 0x483d8b },
    .{ "darkslategray", 0x2f4f4f },
    .{ "darkslategrey", 0x2f4f4f },
    .{ "darkturquoise", 0x00ced1 },
    .{ "darkviolet", 0x9400d3 },
    .{ "deeppink", 0xff1493 },
    .{ "deepskyblue", 0x00bfff },
    .{ "dimgray", 0x696969 },
    .{ "dimgrey", 0x696969 },
    .{ "dodgerblue", 0x1e90ff },
    .{ "firebrick", 0xb22222 },
    .{ "floralwhite", 0xfffaf0 },
    .{ "forestgreen", 0x228b22 },
    .{ "fuchsia", 0xff00ff },
    .{ "gainsboro", 0xdcdcdc },
    .{ "ghostwhite", 0xf8f8ff },
    .{ "gold", 0xffd700 },
    .{ "goldenrod", 0xdaa520 },
    .{ "gray", 0x808080 },
    .{ "grey", 0x808080 },
    .{ "green", 0x008000 },
    .{ "greenyellow", 0xadff2f },
    .{ "honeydew", 0xf0fff0 },
    .{ "hotpink", 0xff69b4 },
    .{ "indianred", 0xcd5c5c },
    .{ "indigo", 0x4b0082 },
    .{ "ivory", 0xfffff0 },
    .{ "khaki", 0xf0e68c },
    .{ "lavender", 0xe6e6fa },
    .{ "lavenderblush", 0xfff0f5 },
    .{ "lawngreen", 0x7cfc00 },
    .{ "lemonchiffon", 0xfffacd },
    .{ "lightblue", 0xadd8e6 },
    .{ "lightcoral", 0xf08080 },
    .{ "lightcyan", 0xe0ffff },
    .{ "lightgoldenrodyellow", 0xfafad2 },
    .{ "lightgray", 0xd3d3d3 },
    .{ "lightgreen", 0x90ee90 },
    .{ "lightgrey", 0xd3d3d3 },
    .{ "lightpink", 0xffb6c1 },
    .{ "lightsalmon", 0xffa07a },
    .{ "lightseagreen", 0x20b2aa },
    .{ "lightskyblue", 0x87cefa },
    .{ "lightslategray", 0x778899 },
    .{ "lightslategrey", 0x778899 },
    .{ "lightsteelblue", 0xb0c4de },
    .{ "lightyellow", 0xffffe0 },
    .{ "lime", 0x00ff00 },
    .{ "limegreen", 0x32cd32 },
    .{ "linen", 0xfaf0e6 },
    .{ "magenta", 0xff00ff },
    .{ "maroon", 0x800000 },
    .{ "mediumaquamarine", 0x66cdaa },
    .{ "mediumblue", 0x0000cd },
    .{ "mediumorchid", 0xba55d3 },
    .{ "mediumpurple", 0x9370db },
    .{ "mediumseagreen", 0x3cb371 },
    .{ "mediumslateblue", 0x7b68ee },
    .{ "mediumspringgreen", 0x00fa9a },
    .{ "mediumturquoise", 0x48d1cc },
    .{ "mediumvioletred", 0xc71585 },
    .{ "midnightblue", 0x191970 },
    .{ "mintcream", 0xf5fffa },
    .{ "mistyrose", 0xffe4e1 },
    .{ "moccasin", 0xffe4b5 },
    .{ "navajowhite", 0xffdead },
    .{ "navy", 0x000080 },
    .{ "oldlace", 0xfdf5e6 },
    .{ "olive", 0x808000 },
    .{ "olivedrab", 0x6b8e23 },
    .{ "orange", 0xffa500 },
    .{ "orangered", 0xff4500 },
    .{ "orchid", 0xda70d6 },
    .{ "palegoldenrod", 0xeee8aa },
    .{ "palegreen", 0x98fb98 },
    .{ "paleturquoise", 0xafeeee },
    .{ "palevioletred", 0xdb7093 },
    .{ "papayawhip", 0xffefd5 },
    .{ "peachpuff", 0xffdab9 },
    .{ "peru", 0xcd853f },
    .{ "pink", 0xffc0cb },
    .{ "plum", 0xdda0dd },
    .{ "powderblue", 0xb0e0e6 },
    .{ "purple", 0x800080 },
    .{ "red", 0xff0000 },
    .{ "rosybrown", 0xbc8f8f },
    .{ "royalblue", 0x4169e1 },
    .{ "saddlebrown", 0x8b4513 },
    .{ "salmon", 0xfa8072 },
    .{ "sandybrown", 0xf4a460 },
    .{ "seagreen", 0x2e8b57 },
    .{ "seashell", 0xfff5ee },
    .{ "sienna", 0xa0522d },
    .{ "silver", 0xc0c0c0 },
    .{ "skyblue", 0x87ceeb },
    .{ "slateblue", 0x6a5acd },
    .{ "slategray", 0x708090 },
    .{ "slategrey", 0x708090 },
    .{ "snow", 0xfffafa },
    .{ "springgreen", 0x00ff7f },
    .{ "steelblue", 0x4682b4 },
    .{ "tan", 0xd2b48c },
    .{ "teal", 0x008080 },
    .{ "thistle", 0xd8bfd8 },
    .{ "tomato", 0xff6347 },
    .{ "turquoise", 0x40e0d0 },
    .{ "violet", 0xee82ee },
    .{ "wheat", 0xf5deb3 },
    .{ "white", 0xffffff },
    .{ "whitesmoke", 0xf5f5f5 },
    .{ "yellow", 0xffff00 },
    .{ "yellowgreen", 0x9acd32 },
};

// ---------------------------------------------------------------------------
// Applying a scheme
// ---------------------------------------------------------------------------

/// Qt's named colors that setColorStyle falls back on.
const dark_blue: Color = .{ .rgb = .{ 0x00, 0x00, 0x80 } };
const blue: Color = .{ .rgb = .{ 0x00, 0x00, 0xff } };
const dark_green: Color = .{ .rgb = .{ 0x00, 0x80, 0x00 } };
const dark_magenta: Color = .{ .rgb = .{ 0x80, 0x00, 0x80 } };
const red: Color = .{ .rgb = .{ 0xff, 0x00, 0x00 } };
const dark_cyan: Color = .{ .rgb = .{ 0x00, 0x80, 0x80 } };
const white: Color = .{ .rgb = .{ 0xff, 0xff, 0xff } };

/// `base` with the editor's colors taken from the scheme.
pub fn apply(base: Theme, file: File) Theme {
    var theme = base;
    const text = file.get("Text") orelse Spec{};
    const text_fg = color(text.foreground) orelse base.text.fg;
    const text_bg = color(text.background) orelse base.text.bg;
    theme.text = .{ .fg = text_fg, .bg = text_bg };

    // setExtraColor: dark cyan without a foreground; the window color,
    // here the text background, without a background.
    const extra = file.get("Extra") orelse Spec{};
    theme.gutter = .{ .fg = color(extra.foreground) orelse dark_cyan, .bg = color(extra.background) orelse text_bg };

    // QPlainTextEdit paints selected text in the palette's Highlight and
    // HighlightedText colors.
    const selection = file.get("Selection") orelse Spec{};
    theme.selection = .{
        .fg = color(selection.foreground) orelse white,
        .bg = color(selection.background) orelse base.selection.bg,
    };
    theme.special_char.bg = text_bg;

    const keyword = schemeStyle(file, "Keyword", text_fg, text_bg, .{ .fg = dark_blue, .bold = true });
    const comment = schemeStyle(file, "Comment", text_fg, text_bg, .{ .fg = dark_green });
    const string = schemeStyle(file, "String", text_fg, text_bg, .{ .fg = dark_green });
    theme.syntax = .init(.{
        .normal = .{ .fg = text_fg, .bg = text_bg },
        .keyword = keyword,
        .data_type = schemeStyle(file, "DataType", text_fg, text_bg, .{ .fg = dark_blue }),
        .function = schemeStyle(file, "Function", text_fg, text_bg, .{ .fg = blue }),
        .predeclared = schemeStyle(file, "Predeclared", text_fg, text_bg, .{ .fg = blue }),
        .builtin_func = schemeStyle(file, "BuiltinFunc", text_fg, text_bg, .{ .fg = blue }),
        .func_decl = schemeStyle(file, "FuncDecl", text_fg, text_bg, .{ .fg = blue }),
        .decimal = schemeStyle(file, "Decimal", text_fg, text_bg, .{ .fg = dark_magenta }),
        .base_n = schemeStyle(file, "BaseN", text_fg, text_bg, .{ .fg = dark_magenta }),
        .float = schemeStyle(file, "Float", text_fg, text_bg, .{ .fg = dark_magenta }),
        .char = schemeStyle(file, "Char", text_fg, text_bg, .{ .fg = dark_green }),
        .string = string,
        .placeholder = schemeStyle(file, "Placeholder", text_fg, text_bg, .{ .fg = string.fg }),
        .comment = comment,
        .todo = schemeStyle(file, "ToDo", text_fg, text_bg, .{ .fg = comment.fg }),
        .alert = schemeStyle(file, "Alert", text_fg, text_bg, .{ .fg = red }),
        .symbol = schemeStyle(file, "Symbol", text_fg, text_bg, .{ .fg = red }),
    });
    return theme;
}

const Fallback = struct { fg: Color, bold: bool = false };

/// setTextCharStyle: a style in the scheme sets its colors, bold and italic;
/// a missing one gets setColorStyle's default.
fn schemeStyle(file: File, name: []const u8, text_fg: Color, text_bg: Color, fallback: Fallback) Style {
    const spec = file.get(name) orelse return .{ .fg = fallback.fg, .bg = text_bg, .bold = fallback.bold };
    return .{
        .fg = color(spec.foreground) orelse text_fg,
        .bg = color(spec.background) orelse text_bg,
        .bold = spec.bold orelse false,
        .italic = spec.italic orelse false,
    };
}

// ---------------------------------------------------------------------------
// Files
// ---------------------------------------------------------------------------

/// The schemes Options lists: the built-in ones and the files in
/// `user_dir`, by id, sorted. Owned, free with `freeIds`.
pub fn listIds(allocator: Allocator, io: std.Io, user_dir: ?[]const u8) ![][]u8 {
    var ids: std.ArrayList([]u8) = .empty;
    errdefer freeIds(allocator, ids.items);
    defer ids.deinit(allocator);
    for (bundled) |entry| {
        const id = try allocator.dupe(u8, entry.id);
        ids.append(allocator, id) catch |err| {
            allocator.free(id);
            return err;
        };
    }
    if (user_dir) |dir_path| user: {
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch break :user;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (iterator.next(io) catch null) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (!std.mem.endsWith(u8, entry.name, ".json") or entry.name.len == ".json".len) continue;
            const stem = entry.name[0 .. entry.name.len - ".json".len];
            if (findBundled(stem) != null) continue;
            const id = try allocator.dupe(u8, stem);
            ids.append(allocator, id) catch |err| {
                allocator.free(id);
                return err;
            };
        }
    }
    std.mem.sort([]u8, ids.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.lessThan);
    return ids.toOwnedSlice(allocator);
}

pub fn freeIds(allocator: Allocator, ids: []const []u8) void {
    for (ids) |id| allocator.free(id);
}

/// The file of a scheme in `user_dir`. Owned.
pub fn userPath(allocator: Allocator, user_dir: []const u8, id: []const u8) ![]u8 {
    const name = try std.fmt.allocPrint(allocator, "{s}.json", .{id});
    defer allocator.free(name);
    return std.fs.path.join(allocator, &.{ user_dir, name });
}

/// Reads a scheme: the user's copy, else the built-in one.
pub fn load(allocator: Allocator, io: std.Io, user_dir: ?[]const u8, id: []const u8) !std.json.Parsed(File) {
    if (user_dir) |dir| {
        const file_path = try userPath(allocator, dir, id);
        defer allocator.free(file_path);
        if (std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(1 << 20))) |bytes| {
            defer allocator.free(bytes);
            return parse(allocator, bytes);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }
    }
    const json = findBundled(id) orelse return error.FileNotFound;
    return parse(allocator, json);
}

/// The file Edit opens: the user's copy, made from the built-in scheme
/// first if there is none. Owned.
pub fn editablePath(allocator: Allocator, io: std.Io, user_dir: []const u8, id: []const u8) ![]u8 {
    const file_path = try userPath(allocator, user_dir, id);
    errdefer allocator.free(file_path);
    const cwd = std.Io.Dir.cwd();
    _ = cwd.statFile(io, file_path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            const json = findBundled(id) orelse return err;
            try cwd.createDirPath(io, user_dir);
            var atomic = try cwd.createFileAtomic(io, file_path, .{ .replace = true });
            defer atomic.deinit(io);
            try atomic.file.writeStreamingAll(io, json);
            try atomic.replace(io);
            return file_path;
        },
        else => |e| return e,
    };
    return file_path;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "parseColor follows QColor::setNamedColor" {
    try testing.expectEqual(Rgb{ 0xc6, 0x78, 0xdd }, parseColor("#C678DD").?);
    try testing.expectEqual(Rgb{ 0x00, 0x99, 0x99 }, parseColor("#099").?);
    try testing.expectEqual(Rgb{ 0x12, 0x34, 0x56 }, parseColor("#ff123456").?);
    try testing.expectEqual(Rgb{ 0x12, 0x34, 0x56 }, parseColor("#123345567").?);
    try testing.expectEqual(Rgb{ 0xff, 0xff, 0x00 }, parseColor("Yellow").?);
    try testing.expectEqual(null, parseColor("#white"));
    try testing.expectEqual(null, parseColor("#0000000"));
    try testing.expectEqual(null, parseColor(""));
}

test "every built-in scheme parses and has LiteIDE's styles" {
    for (bundled) |entry| {
        const parsed = try parse(testing.allocator, entry.json);
        defer parsed.deinit();
        for ([_][]const u8{ "Text", "Keyword", "DataType", "Comment", "String", "Function", "FuncDecl" }) |name| {
            try testing.expect(parsed.value.get(name) != null);
        }
    }
}

test "apply resolves styles against the text colors and falls back" {
    const parsed = try parse(testing.allocator,
        \\{"name":"t","styles":{"Text":{"foreground":"#111111","background":"#222222"},
        \\ "Keyword":{"foreground":"#333333","italic":true},"Comment":{}}}
    );
    defer parsed.deinit();
    const theme = apply(@import("theme.zig").truecolor, parsed.value);
    const text_bg: Color = .{ .rgb = .{ 0x22, 0x22, 0x22 } };
    try testing.expectEqual(Style{ .fg = .{ .rgb = .{ 0x33, 0x33, 0x33 } }, .bg = text_bg, .italic = true }, theme.syntax.get(.keyword));
    // Present without colors: the text's.
    try testing.expectEqual(Style{ .fg = .{ .rgb = .{ 0x11, 0x11, 0x11 } }, .bg = text_bg }, theme.syntax.get(.comment));
    // Missing: setColorStyle's default.
    try testing.expectEqual(Style{ .fg = dark_blue, .bg = text_bg }, theme.syntax.get(.data_type));
    try testing.expectEqual(dark_cyan, theme.gutter.fg);
    try testing.expectEqual(white, theme.selection.fg);
}

test "user copies take the place of built-in schemes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const dir = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/themes", .{tmp.sub_path});
    defer testing.allocator.free(dir);

    const path = try editablePath(testing.allocator, io, dir, "one-dark");
    defer testing.allocator.free(path);
    const copy = try std.Io.Dir.cwd().readFileAlloc(io, path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(copy);
    try testing.expectEqualStrings(findBundled("one-dark").?, copy);

    try tmp.dir.writeFile(io, .{ .sub_path = "themes/one-dark.json", .data = "{\"name\":\"Mine\",\"styles\":{}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/zz-own.json", .data = "{\"name\":\"Own\",\"styles\":{}}" });
    const parsed = try load(testing.allocator, io, dir, "one-dark");
    defer parsed.deinit();
    try testing.expectEqualStrings("Mine", parsed.value.name);

    const ids = try listIds(testing.allocator, io, dir);
    defer {
        freeIds(testing.allocator, ids);
        testing.allocator.free(ids);
    }
    try testing.expectEqual(bundled.len + 1, ids.len);
    try testing.expectEqualStrings("zz-own", ids[ids.len - 1]);
    try testing.expectError(error.FileNotFound, load(testing.allocator, io, dir, "missing"));
}
