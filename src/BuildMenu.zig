//! The build popup: the project's `zig build` steps (from `zig build -l`)
//! and the build configuration, where zedit has LiteIDE's Build menu and
//! Build Configuration dialog. The steps take the place of the actions a
//! LiteBuild definition lists; the two argument fields take the place of
//! its BUILDARGS and TARGETARGS values.
//!
//! Enter on a step runs it; Tab moves between the list and the fields;
//! Enter in a field keeps the edited values, Escape restores them.

const std = @import("std");
const vaxis = @import("vaxis");
const LineEdit = @import("LineEdit.zig");
const Clipboard = @import("Clipboard.zig");
const BuildRunner = @import("BuildRunner.zig");
const text_layout = @import("text_layout.zig");
const Theme = @import("theme.zig").Theme;
const wrap = @import("wrap.zig");
const mouse = @import("mouse.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const BuildMenu = @This();

allocator: Allocator,
visible: bool = false,
/// Runs `zig build -l`.
lister: BuildRunner,
state: State = .loading,
/// The listing, or the failed command's output.
listing: std.ArrayList(u8) = .empty,
steps: std.ArrayList(Step) = .empty,
selected: usize = 0,
top: usize = 0,
focus: Field = .list,
/// Where the step list was drawn last, and whether the left button went
/// down in a field.
list_rect: mouse.Rect = .{},
pressed_field: bool = false,
build_args: LineEdit,
run_args: LineEdit,
/// The field values when the popup was opened, restored by Escape.
saved_build_args: std.ArrayList(u8) = .empty,
saved_run_args: std.ArrayList(u8) = .empty,
/// The step run last; selected when the popup opens again.
last_step: std.ArrayList(u8) = .empty,

pub const list_rows = 12;

pub const State = enum { loading, loaded, failed };

pub const Field = enum { list, build_args, run_args };

/// A line of `zig build -l`; slices of `listing`.
pub const Step = struct {
    name: []const u8,
    description: []const u8,
    default: bool,
};

pub const Action = union(enum) {
    none,
    close,
    /// Run this step; valid until the popup is shown again.
    run: []const u8,
};

pub fn init(allocator: Allocator, io: std.Io) BuildMenu {
    return .{
        .allocator = allocator,
        .lister = BuildRunner.init(allocator, io),
        .build_args = .init(allocator),
        .run_args = .init(allocator),
    };
}

pub fn deinit(self: *BuildMenu) void {
    self.lister.deinit();
    self.listing.deinit(self.allocator);
    self.steps.deinit(self.allocator);
    self.build_args.deinit();
    self.run_args.deinit();
    self.saved_build_args.deinit(self.allocator);
    self.saved_run_args.deinit(self.allocator);
    self.last_step.deinit(self.allocator);
    self.* = undefined;
}

pub fn setClipboard(self: *BuildMenu, clipboard: *Clipboard) void {
    self.build_args.clipboard = clipboard;
    self.run_args.clipboard = clipboard;
}

/// Opens the popup and lists the steps of the build in `cwd`, with the
/// build arguments.
pub fn show(self: *BuildMenu, cwd: []const u8) !void {
    self.lister.shutdown();
    self.visible = true;
    self.focus = .list;
    self.state = .loading;
    self.listing.clearRetainingCapacity();
    self.steps.clearRetainingCapacity();
    self.selected = 0;
    self.top = 0;
    self.saved_build_args.clearRetainingCapacity();
    try self.saved_build_args.appendSlice(self.allocator, self.build_args.value());
    self.saved_run_args.clearRetainingCapacity();
    try self.saved_run_args.appendSlice(self.allocator, self.run_args.value());

    var argv: Argv = .{};
    defer argv.deinit(self.allocator);
    try argv.appendSlice(self.allocator, &.{ "zig", "build", "-l" });
    try argv.split(self.allocator, self.build_args.value());
    self.lister.start(argv.list.items, cwd) catch |err| {
        self.state = .failed;
        try self.listing.print(self.allocator, "Could not start zig: {s}", .{@errorName(err)});
    };
}

pub fn hide(self: *BuildMenu) void {
    self.visible = false;
    self.lister.shutdown();
}

pub fn paste(self: *BuildMenu, text: []const u8) !void {
    switch (self.focus) {
        .list => {},
        .build_args => _ = try self.build_args.insert(text),
        .run_args => _ = try self.run_args.insert(text),
    }
}

/// Collects the listing once `zig build -l` has finished.
pub fn poll(self: *BuildMenu) !void {
    if (!self.lister.running) return;
    const result = try self.lister.poll(&self.listing) orelse return;
    const success = switch (result) {
        .term => |term| term.success(),
        .wait_failed => false,
    };
    if (!success) {
        self.state = .failed;
        return;
    }
    try parseSteps(self.allocator, self.listing.items, &self.steps);
    self.state = .loaded;
    self.selected = 0;
    for (self.steps.items, 0..) |step, i| {
        if (step.default) self.selected = i;
    }
    for (self.steps.items, 0..) |step, i| {
        if (std.mem.eql(u8, step.name, self.last_step.items)) self.selected = i;
    }
    self.scrollToSelection();
}

/// Parses `zig build -l`: one step a line, indented, the name, then
/// "(default)" for the default step, then the description.
pub fn parseSteps(allocator: Allocator, listing: []const u8, steps: *std.ArrayList(Step)) !void {
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!std.mem.startsWith(u8, line, "  ")) continue;
        const rest = std.mem.trimStart(u8, line, " ");
        const name_end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        if (name_end == 0) continue;
        var description = std.mem.trim(u8, rest[name_end..], " ");
        const default = std.mem.startsWith(u8, description, "(default)");
        if (default) description = std.mem.trimStart(u8, description["(default)".len..], " ");
        try steps.append(allocator, .{ .name = rest[0..name_end], .description = description, .default = default });
    }
}

pub fn handleKey(self: *BuildMenu, key: Key) !Action {
    if (key.matches(Key.escape, .{})) {
        _ = try self.build_args.setText(self.saved_build_args.items);
        _ = try self.run_args.setText(self.saved_run_args.items);
        return .close;
    }
    if (key.matches(Key.tab, .{})) {
        self.focus = switch (self.focus) {
            .list => .build_args,
            .build_args => .run_args,
            .run_args => .list,
        };
        return .none;
    }
    if (key.matches(Key.tab, .{ .shift = true })) {
        self.focus = switch (self.focus) {
            .list => .run_args,
            .build_args => .list,
            .run_args => .build_args,
        };
        return .none;
    }
    const enter = key.codepoint == Key.enter or key.codepoint == Key.kp_enter;
    switch (self.focus) {
        .list => {
            if (enter) {
                if (self.state != .loaded or self.steps.items.len == 0) return .none;
                const step = self.steps.items[self.selected];
                self.last_step.clearRetainingCapacity();
                try self.last_step.appendSlice(self.allocator, step.name);
                return .{ .run = step.name };
            }
            self.moveSelection(key);
        },
        .build_args => {
            if (enter) return .close;
            _ = try self.build_args.handleKey(key);
        },
        .run_args => {
            if (enter) return .close;
            _ = try self.run_args.handleKey(key);
        },
    }
    return .none;
}

fn moveSelection(self: *BuildMenu, key: Key) void {
    const count = self.steps.items.len;
    if (count == 0) return;
    if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{})) {
        self.selected -|= 1;
    } else if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{})) {
        self.selected = @min(self.selected + 1, count - 1);
    } else if (key.matchesAny(&.{ Key.page_up, Key.kp_page_up }, .{})) {
        self.selected -|= list_rows;
    } else if (key.matchesAny(&.{ Key.page_down, Key.kp_page_down }, .{})) {
        self.selected = @min(self.selected + list_rows, count - 1);
    } else if (key.matchesAny(&.{ Key.home, Key.kp_home }, .{})) {
        self.selected = 0;
    } else if (key.matchesAny(&.{ Key.end, Key.kp_end }, .{})) {
        self.selected = count - 1;
    } else return;
    self.scrollToSelection();
}

/// A click selects a step and a double click runs it; the fields take
/// clicks and drags; the wheel scrolls the steps.
pub fn handleMouse(self: *BuildMenu, e: mouse.Event) !Action {
    const count = self.steps.items.len;
    if (e.isWheel()) {
        if (self.state != .loaded or !e.in(self.list_rect)) return .none;
        const target = @as(isize, @intCast(self.top)) + e.wheelLines();
        self.top = @min(count -| list_rows, @as(usize, @intCast(@max(0, target))));
        return .none;
    }
    switch (e.kind) {
        .press => {
            self.pressed_field = false;
            if (e.button != .left) return .none;
            if (self.build_args.mousePress(e)) {
                self.focus = .build_args;
                self.pressed_field = true;
            } else if (self.run_args.mousePress(e)) {
                self.focus = .run_args;
                self.pressed_field = true;
            } else if (self.stepAt(e)) |index| {
                self.focus = .list;
                self.selected = index;
                if (e.clicks == 2) return self.handleKey(.{ .codepoint = Key.enter });
            }
        },
        .drag => if (self.pressed_field) {
            (if (self.focus == .build_args) &self.build_args else &self.run_args).mouseDrag(e);
        } else if (self.stepAt(e)) |index| {
            self.selected = index;
        },
        .release => self.pressed_field = false,
        .motion => {},
    }
    return .none;
}

fn stepAt(self: BuildMenu, e: mouse.Event) ?usize {
    if (self.state != .loaded or !e.in(self.list_rect)) return null;
    const index = self.top + @as(usize, @intCast(e.y(self.list_rect)));
    return if (index < self.steps.items.len) index else null;
}

fn scrollToSelection(self: *BuildMenu) void {
    if (self.selected < self.top) self.top = self.selected;
    if (self.selected >= self.top + list_rows) self.top = self.selected + 1 - list_rows;
}

/// Draws the popup in the middle of `area`.
pub fn draw(self: *BuildMenu, area: vaxis.Window, theme: Theme, arena: Allocator) !void {
    // Steps, a blank row, the two fields, the hint.
    const rows: u16 = switch (self.state) {
        .loaded => @intCast(std.math.clamp(self.steps.items.len, 1, list_rows)),
        .loading => 1,
        .failed => list_rows,
    };
    const width: u16 = @min(area.width, @max(@as(u16, 40), @min(area.width -| 4, 90)));
    const hint = switch (self.focus) {
        .list => "Enter runs the step  Tab arguments  Escape closes",
        .build_args, .run_args => "Enter keeps the arguments  Tab next  Escape restores them",
    };
    // The hint wraps under the fields.
    const hint_rows = wrap.textRows(area, hint, width -| 2);
    const inner_rows: u16 = rows + 3 + hint_rows;
    const height: u16 = inner_rows + 2;
    if (width < 20 or area.height < height) return;
    const x: u16 = (area.width - width) / 2;
    const y: u16 = (area.height - height) / 2;
    const box = area.child(.{
        .x_off = x,
        .y_off = y,
        .width = width,
        .height = height,
        .border = .{ .where = .all, .style = theme.border_focused },
    });
    box.clear();
    const title_row = area.child(.{ .x_off = x + 2, .y_off = y, .width = width -| 4, .height = 1 });
    _ = title_row.printSegment(.{ .text = " Build ", .style = theme.border_focused }, .{ .wrap = .none });

    const list = box.child(.{ .height = rows });
    self.list_rect = .of(list);
    switch (self.state) {
        .loading => _ = wrap.printText(list, "Listing the build steps (zig build -l)...", theme.line_number),
        .failed => try drawListing(list, self.listing.items, theme, arena),
        .loaded => if (self.steps.items.len == 0) {
            _ = wrap.printText(list, "The build has no steps.", theme.line_number);
        } else {
            var name_width: usize = 0;
            for (self.steps.items) |step| name_width = @max(name_width, step.name.len + if (step.default) " (default)".len else 0);
            name_width = @min(name_width, box.width / 2);
            const end = @min(self.steps.items.len, self.top + list_rows);
            for (self.steps.items[self.top..end], self.top..) |step, i| {
                const row = list.child(.{ .y_off = @intCast(i - self.top), .height = 1 });
                const selected = i == self.selected;
                var style: vaxis.Style = .{};
                if (selected) {
                    style = if (self.focus == .list) theme.selected else theme.line_number;
                    row.fill(.{ .style = style });
                }
                const label = try std.fmt.allocPrint(arena, "{s}{s}", .{ step.name, if (step.default) " (default)" else "" });
                _ = row.printSegment(.{ .text = try text_layout.sanitize(arena, label), .style = style }, .{ .wrap = .none });
                var description_style = style;
                if (!selected) description_style = theme.line_number;
                _ = row.printSegment(.{ .text = try text_layout.sanitize(arena, step.description), .style = description_style }, .{
                    .col_offset = @intCast(name_width + 2),
                    .wrap = .none,
                });
            }
        },
    }

    const label_width: u16 = "Build arguments: ".len;
    const fields = [_]struct { []const u8, *LineEdit, Field }{
        .{ "Build arguments:", &self.build_args, .build_args },
        .{ "Run arguments:", &self.run_args, .run_args },
    };
    for (fields, 0..) |field, i| {
        const row = box.child(.{ .y_off = @intCast(rows + 1 + i), .height = 1 });
        const focused = self.focus == field[2];
        _ = row.printSegment(.{ .text = field[0], .style = if (focused) .{ .bold = true } else .{} }, .{ .wrap = .none });
        field[1].draw(row.child(.{ .x_off = label_width, .width = row.width -| label_width }), theme, focused);
    }
    _ = wrap.printText(box.child(.{ .y_off = rows + 3, .height = hint_rows }), hint, theme.line_number);
}

/// The last lines of a failed listing that fit.
fn drawListing(win: vaxis.Window, listing: []const u8, theme: Theme, arena: Allocator) !void {
    const trimmed = std.mem.trimEnd(u8, listing, "\r\n \t");
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    const first = lines.items.len -| win.height;
    for (lines.items[first..], 0..) |line, i| {
        const text = try text_layout.sanitize(arena, std.mem.trimEnd(u8, line, "\r"));
        _ = win.printSegment(.{ .text = text, .style = theme.message_error }, .{ .row_offset = @intCast(i), .wrap = .none });
    }
}

/// An argument list whose strings it owns.
pub const Argv = struct {
    list: std.ArrayList([]const u8) = .empty,

    pub fn deinit(argv: *Argv, allocator: Allocator) void {
        for (argv.list.items) |arg| allocator.free(arg);
        argv.list.deinit(allocator);
    }

    pub fn appendSlice(argv: *Argv, allocator: Allocator, args: []const []const u8) !void {
        for (args) |arg| try argv.append(allocator, arg);
    }

    pub fn append(argv: *Argv, allocator: Allocator, arg: []const u8) !void {
        const copy = try allocator.dupe(u8, arg);
        errdefer allocator.free(copy);
        try argv.list.append(allocator, copy);
    }

    /// Appends `command` split into arguments as QProcess::splitCommand
    /// does: whitespace separates, double quotes group, and three quotes in
    /// a row are a literal quote.
    pub fn split(argv: *Argv, allocator: Allocator, command: []const u8) !void {
        var arg: std.ArrayList(u8) = .empty;
        defer arg.deinit(allocator);
        var quote_count: usize = 0;
        var in_quote = false;
        for (command) |char| {
            if (char == '"') {
                quote_count += 1;
                if (quote_count == 3) {
                    quote_count = 0;
                    try arg.append(allocator, char);
                }
                continue;
            }
            if (quote_count > 0) {
                if (quote_count == 1) in_quote = !in_quote;
                quote_count = 0;
            }
            if (!in_quote and std.ascii.isWhitespace(char)) {
                if (arg.items.len > 0) {
                    try argv.append(allocator, arg.items);
                    arg.clearRetainingCapacity();
                }
            } else {
                try arg.append(allocator, char);
            }
        }
        if (arg.items.len > 0) try argv.append(allocator, arg.items);
    }

    /// The command line as shown in the output, quoting arguments with
    /// spaces.
    pub fn format(argv: Argv, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (argv.list.items, 0..) |arg, i| {
            if (i > 0) try writer.writeByte(' ');
            if (arg.len == 0 or std.mem.indexOfAny(u8, arg, " \t\"") != null) {
                try writer.print("\"{s}\"", .{arg});
            } else {
                try writer.writeAll(arg);
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "parseSteps reads zig build -l" {
    const listing =
        \\  install (default)            Copy build artifacts to prefix path
        \\  uninstall                    Remove build artifacts from prefix path
        \\  run                          Build and run zedit
        \\  docs
        \\warning: something
        \\
    ;
    var steps: std.ArrayList(Step) = .empty;
    defer steps.deinit(testing.allocator);
    try parseSteps(testing.allocator, listing, &steps);
    try testing.expectEqual(4, steps.items.len);
    try testing.expectEqualStrings("install", steps.items[0].name);
    try testing.expect(steps.items[0].default);
    try testing.expectEqualStrings("Copy build artifacts to prefix path", steps.items[0].description);
    try testing.expectEqualStrings("run", steps.items[2].name);
    try testing.expect(!steps.items[2].default);
    try testing.expectEqualStrings("", steps.items[3].description);
}

test "Argv.split follows QProcess::splitCommand" {
    var argv: Argv = .{};
    defer argv.deinit(testing.allocator);
    try argv.split(testing.allocator, "  -Doptimize=ReleaseFast \"a b\" c\"d e\"f \"\"\"q\"\"\" \"\" ");
    const expected = [_][]const u8{ "-Doptimize=ReleaseFast", "a b", "cd ef", "\"q\"" };
    try testing.expectEqual(expected.len, argv.list.items.len);
    for (expected, argv.list.items) |want, got| try testing.expectEqualStrings(want, got);
    const line = try std.fmt.allocPrint(testing.allocator, "{f}", .{argv});
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("-Doptimize=ReleaseFast \"a b\" \"cd ef\" \"\"q\"\"", line);
}
