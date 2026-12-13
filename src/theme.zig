//! UI styles. `Theme.select` picks a palette from the capabilities libvaxis
//! detects: 24-bit color, the 16 ANSI colors, or none (NO_COLOR).

const vaxis = @import("vaxis");
const Style = vaxis.Style;
const Color = vaxis.Color;

pub const Theme = struct {
    name: []const u8,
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

    pub fn select(caps: vaxis.Vaxis.Capabilities) Theme {
        if (caps.no_color) return monochrome;
        if (caps.rgb) return truecolor;
        return basic16;
    }
};

fn rgb(hex: u24) Color {
    return .{ .rgb = .{ @truncate(hex >> 16), @truncate(hex >> 8), @truncate(hex) } };
}

/// Foregrounds are mid-tones readable on dark and light backgrounds; wherever
/// a background is set, the foreground is set too.
pub const truecolor: Theme = .{
    .name = "truecolor",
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
};

const black = 0;
const red = 1;
const green = 2;
const yellow = 3;
const blue = 4;
const magenta = 5;
const cyan = 6;
const bright_black = 8;

pub const basic16: Theme = .{
    .name = "16 colors",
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
};

pub const monochrome: Theme = .{
    .name = "no color",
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
};
