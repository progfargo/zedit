//! The output panel: zedit's own messages and the output of build commands.
//!
//! Lines that carry a compiler location ("src/main.zig:7:11: error: ...")
//! can be selected and opened. While a build command is running and its
//! stdin is open, typed text goes to an input line and Enter sends it.

const std = @import("std");
const vaxis = @import("vaxis");
const Theme = @import("theme.zig").Theme;
const text_layout = @import("text_layout.zig");
const diagnostics = @import("diagnostics.zig");
const mouse = @import("mouse.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const OutputPanel = @This();

/// When there are more lines than `max_lines + trim_batch`, the oldest
/// `trim_batch` lines are dropped in one go.
const max_lines = 10_000;
const trim_batch = 1_000;

allocator: Allocator,
lines: std.ArrayList(Line) = .empty,
/// Process output after the last newline.
partial: std.ArrayList(u8) = .empty,

/// Highlighted line, or null when following the newest output.
selected: ?usize = null,
/// First visible line when not following.
top: usize = 0,
/// Rows available for lines in the last draw.
view_height: usize = 1,
/// The first line shown after the wheel scrolled; null to show the
/// selection or the newest output.
pinned_top: ?usize = null,
/// Where the lines were drawn last.
lines_rect: mouse.Rect = .{},

/// Must match the method libvaxis uses to measure graphemes on screen.
width_method: text_layout.WidthMethod = .wcwidth,

/// Whether typed text is collected for the running process.
input_enabled: bool = false,
input: std.ArrayList(u8) = .empty,
/// Returned by `handleKey` for `.send_input`; valid until the next call.
input_line: std.ArrayList(u8) = .empty,

pub const Kind = enum { info, success, warning, err, command, output };

pub const Location = struct {
    /// Raw path bytes, owned.
    path: []u8,
    line: usize,
    column: usize,
    severity: diagnostics.Severity,
};

const Line = struct {
    kind: Kind,
    /// Sanitized for the terminal, owned.
    text: []u8,
    location: ?Location = null,

    fn deinit(line: Line, allocator: Allocator) void {
        allocator.free(line.text);
        if (line.location) |location| allocator.free(location.path);
    }
};

pub const Action = union(enum) {
    none,
    jump: Location,
    /// The text to write to the process, including the newline.
    send_input: []const u8,
    close_input,
};

pub fn init(allocator: Allocator) OutputPanel {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *OutputPanel) void {
    for (self.lines.items) |line| line.deinit(self.allocator);
    self.lines.deinit(self.allocator);
    self.partial.deinit(self.allocator);
    self.input.deinit(self.allocator);
    self.input_line.deinit(self.allocator);
    self.* = undefined;
}

pub fn clear(self: *OutputPanel) void {
    for (self.lines.items) |line| line.deinit(self.allocator);
    self.lines.clearRetainingCapacity();
    self.partial.clearRetainingCapacity();
    self.selected = null;
    self.top = 0;
}

/// Adds a formatted message. Out of memory drops the message rather than
/// failing the operation being reported.
pub fn print(self: *OutputPanel, kind: Kind, comptime format: []const u8, args: anytype) void {
    const raw = std.fmt.allocPrint(self.allocator, format, args) catch return;
    defer self.allocator.free(raw);
    const text = text_layout.sanitize(self.allocator, raw) catch return;
    self.appendLine(.{ .kind = kind, .text = text });
}

/// Adds raw process output; complete lines become panel lines.
pub fn appendOutput(self: *OutputPanel, bytes: []const u8) Allocator.Error!void {
    var rest = bytes;
    while (std.mem.indexOfScalar(u8, rest, '\n')) |newline| {
        try self.partial.appendSlice(self.allocator, rest[0..newline]);
        try self.addOutputLine(self.partial.items);
        self.partial.clearRetainingCapacity();
        rest = rest[newline + 1 ..];
    }
    try self.partial.appendSlice(self.allocator, rest);
}

/// Adds output that did not end with a newline.
pub fn flushOutput(self: *OutputPanel) Allocator.Error!void {
    if (self.partial.items.len == 0) return;
    try self.addOutputLine(self.partial.items);
    self.partial.clearRetainingCapacity();
}

fn addOutputLine(self: *OutputPanel, raw: []const u8) Allocator.Error!void {
    const cleaned = try diagnostics.cleanOutputLine(self.allocator, raw);
    defer self.allocator.free(cleaned);

    const text = try text_layout.sanitize(self.allocator, cleaned);
    errdefer self.allocator.free(text);

    var line: Line = .{ .kind = .output, .text = text };
    if (diagnostics.parseLocation(cleaned)) |location| {
        line.location = .{
            .path = try self.allocator.dupe(u8, location.path),
            .line = location.line,
            .column = location.column,
            .severity = location.severity,
        };
        line.kind = switch (location.severity) {
            .err => .err,
            .warning => .warning,
            .note => .info,
        };
    }
    self.appendLine(line);
}

/// Takes ownership of `line`; frees it if it cannot be stored.
fn appendLine(self: *OutputPanel, line: Line) void {
    self.lines.append(self.allocator, line) catch {
        line.deinit(self.allocator);
        return;
    };
    if (self.lines.items.len > max_lines + trim_batch) {
        for (self.lines.items[0..trim_batch]) |old| old.deinit(self.allocator);
        self.lines.replaceRangeAssumeCapacity(0, trim_batch, &.{});
        if (self.selected) |selected| self.selected = selected -| trim_batch;
        self.top -|= trim_batch;
    }
}

pub fn setInputEnabled(self: *OutputPanel, enabled: bool) void {
    self.input_enabled = enabled;
    if (!enabled) self.input.clearRetainingCapacity();
}

/// The wheel scrolls; a click selects a line and a double click on a
/// line with a location opens it (LiteBuild's dbclickBuildOutput).
pub fn handleMouse(self: *OutputPanel, e: mouse.Event) ?Location {
    const count = self.lines.items.len;
    if (e.isWheel()) {
        const lines = e.wheelLines();
        const last_top = count -| self.view_height;
        const target = @as(isize, @intCast(self.pinned_top orelse self.top)) + lines;
        const top: usize = @min(last_top, @as(usize, @intCast(@max(0, target))));
        // At the end it follows the output again.
        self.pinned_top = if (top >= last_top and self.selected == null) null else top;
        return null;
    }
    if (e.button != .left or (e.kind != .press and e.kind != .drag)) return null;
    if (!e.in(self.lines_rect)) return null;
    const index = self.top + @as(usize, @intCast(e.y(self.lines_rect)));
    if (index >= count) return null;
    self.selected = index;
    self.pinned_top = null;
    if (e.kind == .press and e.clicks == 2) return self.lines.items[index].location;
    return null;
}

pub fn handleKey(self: *OutputPanel, key: Key) Allocator.Error!Action {
    const count = self.lines.items.len;
    self.pinned_top = null;

    if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{})) {
        if (count > 0) self.select((self.selected orelse count) -| 1);
    } else if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{})) {
        if (self.selected) |selected| self.select(selected + 1);
    } else if (key.matchesAny(&.{ Key.page_up, Key.kp_page_up }, .{})) {
        if (count > 0) self.select((self.selected orelse count) -| self.view_height);
    } else if (key.matchesAny(&.{ Key.page_down, Key.kp_page_down }, .{})) {
        if (self.selected) |selected| self.select(selected + self.view_height);
    } else if (key.matchesAny(&.{ Key.home, Key.kp_home }, .{})) {
        if (count > 0) self.select(0);
    } else if (key.matchesAny(&.{ Key.end, Key.kp_end }, .{})) {
        self.selected = null;
    } else if (key.matchesAny(&.{ Key.enter, Key.kp_enter }, .{})) {
        if (self.input.items.len == 0) {
            if (self.selectedLocation()) |location| return .{ .jump = location };
        }
        if (self.input_enabled) {
            self.input_line.clearRetainingCapacity();
            try self.input_line.appendSlice(self.allocator, self.input.items);
            try self.input_line.append(self.allocator, '\n');
            self.input.clearRetainingCapacity();
            return .{ .send_input = self.input_line.items };
        }
    } else if (key.matches('d', .{ .ctrl = true })) {
        if (self.input_enabled) return .close_input;
    } else if (key.matches(Key.backspace, .{})) {
        const start = text_layout.prevBoundary(self.input.items, self.input.items.len);
        self.input.shrinkRetainingCapacity(start);
    } else if (self.input_enabled) {
        if (key.text) |text| {
            const shortcut = key.mods.ctrl != key.mods.alt;
            if (!shortcut and isPrintable(text)) try self.input.appendSlice(self.allocator, text);
        }
    }
    return .none;
}

fn isPrintable(text: []const u8) bool {
    if (text.len == 0 or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

/// Selects `index`; selecting past the end resumes following new output.
fn select(self: *OutputPanel, index: usize) void {
    self.selected = if (index >= self.lines.items.len) null else index;
}

fn selectedLocation(self: *OutputPanel) ?Location {
    const index = self.selected orelse return null;
    return self.lines.items[index].location;
}

/// Selects the next (or previous) error or warning, wrapping around.
pub fn nextProblem(self: *OutputPanel, forward: bool) ?Location {
    const count = self.lines.items.len;
    if (count == 0) return null;
    var index = self.selected orelse if (forward) count - 1 else 0;
    for (0..count) |_| {
        index = if (forward) (index + 1) % count else (index + count - 1) % count;
        const line = self.lines.items[index];
        if (line.location) |location| {
            if (location.severity != .note) {
                self.selected = index;
                self.pinned_top = null;
                return location;
            }
        }
    }
    return null;
}

pub fn draw(self: *OutputPanel, win: vaxis.Window, theme: Theme, focused: bool) void {
    if (win.height == 0) return;
    const input_rows: u16 = if (self.input_enabled) 1 else 0;
    const height: usize = win.height -| input_rows;
    self.view_height = @max(height, 1);
    const count = self.lines.items.len;

    self.lines_rect = .of(win.child(.{ .height = @intCast(height) }));
    if (self.pinned_top) |top| {
        self.top = @min(top, count -| height);
    } else if (self.selected) |selected| {
        if (selected < self.top) self.top = selected;
        if (selected >= self.top + height) self.top = selected + 1 - height;
    } else {
        self.top = count -| height;
    }

    const end = @min(count, self.top + height);
    for (self.lines.items[self.top..end], 0..) |line, i| {
        const row: u16 = @intCast(i);
        var style = switch (line.kind) {
            .info, .output => theme.message_info,
            .success => theme.message_success,
            .warning => theme.message_warning,
            .err => theme.message_error,
            .command => theme.message_command,
        };
        if (focused and self.selected == self.top + i) {
            style.fg = theme.selected.fg;
            style.bg = theme.selected.bg;
            style.reverse = theme.selected.reverse;
            win.child(.{ .y_off = row, .height = 1 }).fill(.{ .style = theme.selected });
        }
        _ = win.printSegment(.{ .text = line.text, .style = style }, .{ .row_offset = row, .wrap = .none });
    }

    if (self.input_enabled) {
        const row: u16 = win.height - 1;
        const prompt = win.printSegment(.{ .text = "> ", .style = theme.message_command }, .{ .row_offset = row, .wrap = .none });
        const input_win = win.child(.{ .x_off = prompt.col, .y_off = row, .height = 1 });
        const input_width = text_layout.columnOf(self.input.items, self.input.items.len, self.width_method);
        const scroll = (input_width + 1) -| input_win.width;
        drawInput(input_win, self.input.items, scroll, self.width_method);
        if (focused) win.showCursor(prompt.col + @as(u16, @intCast(input_width - scroll)), row);
    }
}

/// The input holds only printable, valid UTF-8 (see `isPrintable`), so every
/// unit is a grapheme.
fn drawInput(win: vaxis.Window, text: []const u8, scroll: usize, method: text_layout.WidthMethod) void {
    var column: usize = 0;
    var units = text_layout.UnitIterator.init(text);
    while (units.next()) |unit| {
        const width = unit.width(text, column, method);
        defer column += width;
        if (column < scroll) continue;
        const x = column - scroll;
        if (x + width > win.width) return;
        win.writeCell(@intCast(x), 0, .{ .char = .{ .grapheme = unit.bytes(text), .width = @intCast(width) } });
    }
}
