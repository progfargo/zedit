//! UI styles. `Theme.select` picks a palette from the capabilities libvaxis
//! detects: 24-bit color, the 16 ANSI colors, or none (NO_COLOR).

const std = @import("std");
const vaxis = @import("vaxis");
const Category = @import("syntax.zig").Category;
const Style = vaxis.Style;
const Color = vaxis.Color;

pub const Theme = struct {
    name: []const u8,
    /// The editor's text and background (a color scheme's Text); the
    /// terminal's own colors by default.
    text: Style = .{},
    /// The editor's line numbers (a color scheme's Extra).
    gutter: Style,
    border: Style,
    border_focused: Style,
    line_number: Style,
    /// Control characters and invalid bytes shown as "^M" / "<FF>".
    special_char: Style,
    directory: Style,
    selected: Style,
    status_bar: Style,
    message_info: Style,
    message_success: Style,
    message_warning: Style,
    message_error: Style,
    /// Commands zedit runs ("$ zig build") and the input prompt.
    message_command: Style,
    /// Applied over the syntax style of selected text: its background, or
    /// reverse video.
    selection: Style,
    /// Applied over matches of the find panel's pattern; LiteIDE outlines
    /// them.
    find_match: Style,
    /// Text fields such as the find panel's inputs.
    input: Style,
    /// The match in a File Search result line.
    search_highlight: Style,
    /// The menu bar and its pull-down menus.
    menu: Style,
    /// The selected title or item.
    menu_selected: Style,
    /// The item whose submenu is open.
    menu_open: Style,
    menu_disabled: Style,
    /// One style per LiteIDE color-scheme entry.
    syntax: SyntaxStyles,

    pub fn select(caps: vaxis.Vaxis.Capabilities) Theme {
        if (caps.no_color) return monochrome;
        if (caps.rgb) return truecolor;
        return basic16;
    }
};

pub const SyntaxStyles = std.EnumArray(Category, Style);

fn rgb(hex: u24) Color {
    return .{ .rgb = .{ @truncate(hex >> 16), @truncate(hex >> 8), @truncate(hex) } };
}

/// Foregrounds are mid-tones readable on dark and light backgrounds; wherever
/// a background is set, the foreground is set too.
pub const truecolor: Theme = .{
    .name = "truecolor",
    .gutter = .{ .fg = rgb(0x7f848e) },
    .border = .{ .fg = rgb(0x5c6370) },
    .border_focused = .{ .fg = rgb(0x4fa3e0), .bold = true },
    .line_number = .{ .fg = rgb(0x7f848e) },
    .special_char = .{ .fg = rgb(0xc678dd) },
    .directory = .{ .fg = rgb(0x4fa3e0), .bold = true },
    .selected = .{ .fg = rgb(0xf0f0f0), .bg = rgb(0x3e4c5e) },
    .status_bar = .{ .fg = rgb(0x1c1f24), .bg = rgb(0x4fa3e0) },
    .message_info = .{},
    .message_success = .{ .fg = rgb(0x5fa857) },
    .message_warning = .{ .fg = rgb(0xc89a2c) },
    .message_error = .{ .fg = rgb(0xd9534f), .bold = true },
    .message_command = .{ .fg = rgb(0x4fa3e0), .bold = true },
    .selection = .{ .bg = rgb(0x264f78) },
    .find_match = .{ .ul = rgb(0xc89a2c), .ul_style = .single },
    .input = .{ .fg = rgb(0xdcdfe4), .bg = rgb(0x2c313a) },
    // LiteIDE's result highlight color (56, 169, 235).
    .search_highlight = .{ .fg = rgb(0x1c1f24), .bg = rgb(0x38a9eb) },
    .menu = .{ .fg = rgb(0x1c1f24), .bg = rgb(0xc8ccd4) },
    .menu_selected = .{ .fg = rgb(0x1c1f24), .bg = rgb(0x4fa3e0) },
    .menu_open = .{ .fg = rgb(0x1c1f24), .bg = rgb(0x9aa3ae) },
    .menu_disabled = .{ .fg = rgb(0x7f848e), .bg = rgb(0xc8ccd4) },
    // LiteIDE's default scheme assigns the categories below; its colors are
    // for a white background, so these are mid-tones in the same hues.
    // Function, FuncDecl and Symbol are plain text there.
    .syntax = .init(.{
        .normal = .{},
        .keyword = .{ .fg = rgb(0x5f8fd8), .bold = true },
        .data_type = .{ .fg = rgb(0x5f8fd8) },
        .function = .{},
        .predeclared = .{ .fg = rgb(0x5f8fd8) },
        .builtin_func = .{ .fg = rgb(0x5f8fd8) },
        .func_decl = .{},
        .decimal = .{ .fg = rgb(0xb072c8) },
        .base_n = .{ .fg = rgb(0xb072c8) },
        .float = .{ .fg = rgb(0xb072c8) },
        .char = .{ .fg = rgb(0xc8705a) },
        .string = .{ .fg = rgb(0x5fa857) },
        .placeholder = .{ .fg = rgb(0x3aa8a8) },
        .comment = .{ .fg = rgb(0x5f9a5f) },
        .todo = .{ .fg = rgb(0x5f9a5f), .bold = true, .reverse = true },
        .alert = .{ .fg = rgb(0xd9534f) },
        .symbol = .{},
    }),
};

const black = 0;
const red = 1;
const green = 2;
const yellow = 3;
const blue = 4;
const magenta = 5;
const cyan = 6;
const white = 7;
const bright_black = 8;

pub const basic16: Theme = .{
    .name = "16 colors",
    .gutter = .{ .fg = .{ .index = bright_black } },
    .border = .{ .fg = .{ .index = bright_black } },
    .border_focused = .{ .fg = .{ .index = cyan }, .bold = true },
    .line_number = .{ .fg = .{ .index = bright_black } },
    .special_char = .{ .fg = .{ .index = magenta } },
    .directory = .{ .fg = .{ .index = blue }, .bold = true },
    .selected = .{ .reverse = true },
    .status_bar = .{ .fg = .{ .index = black }, .bg = .{ .index = cyan } },
    .message_info = .{},
    .message_success = .{ .fg = .{ .index = green } },
    .message_warning = .{ .fg = .{ .index = yellow } },
    .message_error = .{ .fg = .{ .index = red }, .bold = true },
    .message_command = .{ .fg = .{ .index = cyan }, .bold = true },
    .selection = .{ .reverse = true },
    .find_match = .{ .ul_style = .single },
    .input = .{ .ul_style = .single },
    .search_highlight = .{ .reverse = true },
    .menu = .{ .fg = .{ .index = black }, .bg = .{ .index = white } },
    .menu_selected = .{ .fg = .{ .index = black }, .bg = .{ .index = green } },
    .menu_open = .{ .fg = .{ .index = black }, .bg = .{ .index = cyan } },
    .menu_disabled = .{ .fg = .{ .index = bright_black }, .bg = .{ .index = white } },
    .syntax = .init(.{
        .normal = .{},
        .keyword = .{ .fg = .{ .index = blue }, .bold = true },
        .data_type = .{ .fg = .{ .index = blue } },
        .function = .{},
        .predeclared = .{ .fg = .{ .index = blue } },
        .builtin_func = .{ .fg = .{ .index = blue } },
        .func_decl = .{},
        .decimal = .{ .fg = .{ .index = magenta } },
        .base_n = .{ .fg = .{ .index = magenta } },
        .float = .{ .fg = .{ .index = magenta } },
        .char = .{ .fg = .{ .index = red } },
        .string = .{ .fg = .{ .index = green } },
        .placeholder = .{ .fg = .{ .index = cyan } },
        .comment = .{ .fg = .{ .index = green } },
        .todo = .{ .fg = .{ .index = green }, .bold = true, .reverse = true },
        .alert = .{ .fg = .{ .index = red } },
        .symbol = .{},
    }),
};

pub const monochrome: Theme = .{
    .name = "no color",
    .gutter = .{ .dim = true },
    .border = .{ .dim = true },
    .border_focused = .{ .bold = true },
    .line_number = .{ .dim = true },
    .special_char = .{ .reverse = true },
    .directory = .{ .bold = true },
    .selected = .{ .reverse = true },
    .status_bar = .{ .reverse = true },
    .message_info = .{},
    .message_success = .{},
    .message_warning = .{ .bold = true },
    .message_error = .{ .bold = true },
    .message_command = .{ .bold = true },
    .selection = .{ .reverse = true },
    .find_match = .{ .ul_style = .single },
    .input = .{ .ul_style = .single },
    .search_highlight = .{ .reverse = true },
    .menu = .{ .reverse = true },
    .menu_selected = .{ .bold = true },
    .menu_open = .{},
    .menu_disabled = .{ .reverse = true, .dim = true },
    .syntax = .init(.{
        .normal = .{},
        .keyword = .{ .bold = true },
        .data_type = .{},
        .function = .{},
        .predeclared = .{},
        .builtin_func = .{},
        .func_decl = .{},
        .decimal = .{},
        .base_n = .{},
        .float = .{},
        .char = .{},
        .string = .{},
        .placeholder = .{},
        .comment = .{ .dim = true },
        .todo = .{ .bold = true, .reverse = true },
        .alert = .{ .bold = true },
        .symbol = .{},
    }),
};
