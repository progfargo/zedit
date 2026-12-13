//! The path popup zedit uses where LiteIDE shows a dialog: New File
//! (NewFileDialog's name and location in one path), Save As
//! (QFileDialog::getSaveFileName), Open File and Open Folder
//! (getOpenFileNames, getExistingDirectory). Enter accepts, Escape cancels;
//! a problem with the path is shown under the input and the popup stays
//! open.
//!
//! Under the input, as a file dialog shows the folder, are the entries of
//! the folder the input is in whose names start with what follows the last
//! '/': ".." first, then folders, then files (only folders for Open
//! Folder), each sorted ignoring case; hidden entries only once a '.' is
//! typed. Up and Down choose an entry; Enter on a folder goes into it, on
//! a file takes its path and accepts. Without a chosen entry Enter accepts
//! the input.

const std = @import("std");
const vaxis = @import("vaxis");
const LineEdit = @import("LineEdit.zig");
const Clipboard = @import("Clipboard.zig");
const Theme = @import("theme.zig").Theme;
const wrap = @import("wrap.zig");
const mouse = @import("mouse.zig");
const text_layout = @import("text_layout.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const PathPrompt = @This();

allocator: Allocator,
io: std.Io,
visible: bool = false,
title: []const u8 = "",
input: LineEdit,
/// Shown under the input; empty for the hint.
message: std.ArrayList(u8) = .empty,
show_files: bool = true,
/// The entries of the input's folder that match it; names owned.
entries: std.ArrayList(Entry) = .empty,
/// An index into `entries`.
selected: ?usize = null,
scroll: usize = 0,
/// False after the wheel scrolled the selection out of view.
follow_selection: bool = true,
/// Where the list was drawn last, and whether the left button went down
/// in the field.
list_rect: mouse.Rect = .{},
pressed_input: bool = false,

pub const Action = enum { none, cancel, accept };

pub const Kind = enum { files, folders };

pub const Entry = struct {
    name: []u8,
    is_dir: bool,

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        if (a.is_dir != b.is_dir) return a.is_dir;
        return std.ascii.lessThanIgnoreCase(a.name, b.name);
    }
};

const list_rows = 12;
/// A folder with more entries than this lists only the first ones read.
const max_entries = 10_000;

pub fn init(allocator: Allocator, io: std.Io) PathPrompt {
    return .{ .allocator = allocator, .io = io, .input = .init(allocator) };
}

pub fn deinit(self: *PathPrompt) void {
    self.input.deinit();
    self.message.deinit(self.allocator);
    self.clearEntries();
    self.entries.deinit(self.allocator);
    self.* = undefined;
}

fn clearEntries(self: *PathPrompt) void {
    for (self.entries.items) |entry| self.allocator.free(entry.name);
    self.entries.clearRetainingCapacity();
    self.selected = null;
    self.scroll = 0;
}

/// The folder part of the input, with its separator, and the name part.
fn split(text: []const u8) struct { folder: []const u8, name: []const u8 } {
    const slash = std.mem.lastIndexOfScalar(u8, text, '/') orelse return .{ .folder = "", .name = text };
    return .{ .folder = text[0 .. slash + 1], .name = text[slash + 1 ..] };
}

/// Reads the input's folder again.
fn updateEntries(self: *PathPrompt) !void {
    self.clearEntries();
    const parts = split(self.input.value());
    const folder = if (parts.folder.len == 0) "." else parts.folder;
    var dir = std.Io.Dir.cwd().openDir(self.io, folder, .{ .iterate = true }) catch return;
    defer dir.close(self.io);
    // ".." while the folder has a parent.
    if (parts.name.len == 0 and !std.mem.eql(u8, parts.folder, "/")) {
        const name = try self.allocator.dupe(u8, "..");
        self.entries.append(self.allocator, .{ .name = name, .is_dir = true }) catch |err| {
            self.allocator.free(name);
            return err;
        };
    }
    const first_sorted = self.entries.items.len;
    var iterator = dir.iterate();
    while (iterator.next(self.io) catch null) |entry| {
        if (self.entries.items.len >= max_entries) break;
        if (entry.name.len == 0) continue;
        if (entry.name[0] == '.' and (parts.name.len == 0 or parts.name[0] != '.')) continue;
        if (!std.mem.startsWith(u8, entry.name, parts.name)) continue;
        const is_dir = switch (entry.kind) {
            .directory => true,
            .sym_link, .unknown => if (dir.statFile(self.io, entry.name, .{})) |stat| stat.kind == .directory else |_| false,
            else => false,
        };
        if (!is_dir and !self.show_files) continue;
        const name = try self.allocator.dupe(u8, entry.name);
        self.entries.append(self.allocator, .{ .name = name, .is_dir = is_dir }) catch |err| {
            self.allocator.free(name);
            return err;
        };
    }
    std.mem.sort(Entry, self.entries.items[first_sorted..], {}, Entry.lessThan);
}

/// Replaces the name part of the input with `name`, and a separator for a
/// folder; ".." goes up a level.
fn enter(self: *PathPrompt, entry: Entry) !void {
    const parts = split(self.input.value());
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(self.allocator);
    if (std.mem.eql(u8, entry.name, "..")) {
        const folder = std.mem.trimEnd(u8, parts.folder, "/");
        const base = std.fs.path.basename(folder);
        if (folder.len == 0 or std.mem.eql(u8, base, "..") or std.mem.eql(u8, base, ".")) {
            try text.print(self.allocator, "{s}../", .{parts.folder});
        } else {
            try text.appendSlice(self.allocator, folder[0 .. folder.len - base.len]);
            if (text.items.len == 0) try text.appendSlice(self.allocator, "./");
        }
    } else {
        try text.print(self.allocator, "{s}{s}{s}", .{ parts.folder, entry.name, if (entry.is_dir) "/" else "" });
    }
    _ = try self.input.setText(text.items);
    try self.updateEntries();
}

pub fn setClipboard(self: *PathPrompt, clipboard: *Clipboard) void {
    self.input.clipboard = clipboard;
}

/// `title` must outlive the popup.
pub fn show(self: *PathPrompt, title: []const u8, initial: []const u8, kind: Kind) !void {
    self.visible = true;
    self.title = title;
    self.show_files = kind == .files;
    self.message.clearRetainingCapacity();
    _ = try self.input.setText(initial);
    try self.updateEntries();
}

pub fn hide(self: *PathPrompt) void {
    self.visible = false;
    self.clearEntries();
}

/// The path as entered, without surrounding whitespace (as LiteIDE trims).
pub fn path(self: PathPrompt) []const u8 {
    return std.mem.trim(u8, self.input.value(), " \t");
}

pub fn fail(self: *PathPrompt, comptime format: []const u8, args: anytype) void {
    self.message.clearRetainingCapacity();
    self.message.print(self.allocator, format, args) catch {};
}

pub fn paste(self: *PathPrompt, text: []const u8) !void {
    if (try self.input.insert(text) == .changed) {
        self.message.clearRetainingCapacity();
        try self.updateEntries();
    }
}

/// The field takes clicks and drags; in the list a click selects an
/// entry and a double click does what Enter does with it.
pub fn handleMouse(self: *PathPrompt, e: mouse.Event) !Action {
    const count = self.entries.items.len;
    if (e.isWheel()) {
        const lines = e.wheelLines();
        const rows: usize = self.list_rect.height;
        const target = @as(isize, @intCast(self.scroll)) + lines;
        self.scroll = @min(count -| rows, @as(usize, @intCast(@max(0, target))));
        self.follow_selection = false;
        return .none;
    }
    switch (e.kind) {
        .press => {
            self.pressed_input = false;
            if (e.button != .left) return .none;
            if (self.input.mousePress(e)) {
                self.pressed_input = true;
                self.selected = null;
                return .none;
            }
            const index = self.entryAt(e) orelse return .none;
            self.selected = index;
            self.follow_selection = true;
            if (e.clicks == 2) return self.handleKey(.{ .codepoint = Key.enter });
        },
        .drag => if (self.pressed_input) {
            self.input.mouseDrag(e);
        } else if (self.entryAt(e)) |index| {
            self.selected = index;
            self.follow_selection = true;
        },
        .release => self.pressed_input = false,
        .motion => {},
    }
    return .none;
}

fn entryAt(self: PathPrompt, e: mouse.Event) ?usize {
    if (!e.in(self.list_rect)) return null;
    const index = self.scroll + @as(usize, @intCast(e.y(self.list_rect)));
    return if (index < self.entries.items.len) index else null;
}

pub fn handleKey(self: *PathPrompt, key: Key) !Action {
    self.follow_selection = true;
    if (key.matches(Key.escape, .{})) return .cancel;
    if (key.codepoint == Key.enter or key.codepoint == Key.kp_enter) {
        if (self.selected) |index| {
            const entry = self.entries.items[index];
            self.message.clearRetainingCapacity();
            try self.enter(entry);
            if (entry.is_dir) return .none;
        }
        if (self.path().len == 0) return .none;
        return .accept;
    }
    const count = self.entries.items.len;
    if (count > 0) {
        const step: ?isize = if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{}))
            -1
        else if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{}))
            1
        else if (key.matchesAny(&.{ Key.page_up, Key.kp_page_up }, .{}))
            -list_rows
        else if (key.matchesAny(&.{ Key.page_down, Key.kp_page_down }, .{}))
            list_rows
        else
            null;
        if (step) |delta| {
            // Up from the first entry goes back to the input.
            const current: isize = if (self.selected) |index| @intCast(index) else -1;
            const next = current + delta;
            self.selected = if (next < 0) null else @intCast(@min(next, @as(isize, @intCast(count - 1))));
            return .none;
        }
    }
    if (try self.input.handleKey(key) == .changed) {
        self.message.clearRetainingCapacity();
        try self.updateEntries();
    }
    return .none;
}

/// Draws the popup in the middle of `area`.
pub fn draw(self: *PathPrompt, area: vaxis.Window, theme: Theme, arena: Allocator) !void {
    const width: u16 = @min(area.width, @max(@as(u16, 40), @min(area.width -| 4, 72)));
    const shown: u16 = @intCast(@min(self.entries.items.len, list_rows));
    // The message or hint under the field wraps.
    const message, const message_style = if (self.message.items.len > 0)
        .{ self.message.items, theme.message_error }
    else
        .{ "Up/Down choose, Enter opens a folder or accepts, Escape cancels", theme.line_number };
    const message_rows = wrap.textRows(area, message, width -| 2);
    const height: u16 = @min(area.height, 3 + message_rows + shown);
    if (width < 8 or height < 4) return;
    const y: u16 = (area.height - height) / 2;
    const box = area.child(.{
        .x_off = @intCast((area.width - width) / 2),
        .y_off = y,
        .width = width,
        .height = height,
        .border = .{ .where = .all, .style = theme.border_focused },
    });
    box.clear();
    const top = area.child(.{ .x_off = @intCast((area.width - width) / 2 + 2), .y_off = y, .width = width -| 4, .height = 1 });
    _ = top.printSegment(.{ .text = self.title, .style = theme.border_focused }, .{ .wrap = .none });
    self.input.draw(box.child(.{ .height = 1 }), theme, true);
    _ = wrap.printText(box.child(.{ .y_off = 1, .height = message_rows }), message, message_style);

    const list = box.child(.{ .y_off = 1 + message_rows, .height = box.height -| (1 + message_rows) });
    self.list_rect = .of(list);
    const rows: usize = list.height;
    if (rows == 0) return;
    if (self.selected) |index| if (self.follow_selection) {
        if (index < self.scroll) self.scroll = index;
        if (index >= self.scroll + rows) self.scroll = index - rows + 1;
    };
    self.scroll = @min(self.scroll, self.entries.items.len -| rows);
    const end = @min(self.entries.items.len, self.scroll + rows);
    for (self.entries.items[self.scroll..end], 0..) |entry, i| {
        const line = list.child(.{ .y_off = @intCast(i), .height = 1 });
        const is_selected = self.selected == self.scroll + i;
        const style = if (is_selected) theme.selected else if (entry.is_dir) theme.directory else vaxis.Style{};
        if (is_selected) line.fill(.{ .style = style });
        const name = try text_layout.sanitize(arena, entry.name);
        const text = if (entry.is_dir) try std.fmt.allocPrint(arena, "{s}/", .{name}) else name;
        _ = line.printSegment(.{ .text = text, .style = style }, .{ .wrap = .none });
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "path prompt trims, refuses empty input and clears errors on edit" {
    var prompt: PathPrompt = .init(testing.allocator, testing.io);
    defer prompt.deinit();
    try prompt.show(" Save As ", "  ", .files);
    try testing.expectEqual(Action.none, try prompt.handleKey(.{ .codepoint = Key.enter }));
    _ = try prompt.input.setText(" src/a.zig ");
    try testing.expectEqualStrings("src/a.zig", prompt.path());
    try testing.expectEqual(Action.accept, try prompt.handleKey(.{ .codepoint = Key.enter }));
    prompt.fail("{s} exists", .{"x"});
    try testing.expectEqualStrings("x exists", prompt.message.items);
    _ = try prompt.handleKey(.{ .codepoint = 'b', .text = "b" });
    try testing.expectEqualStrings("", prompt.message.items);
    try testing.expectEqual(Action.cancel, try prompt.handleKey(.{ .codepoint = Key.escape }));
}

fn entryNames(prompt: *PathPrompt, out: *std.ArrayList(u8)) ![]const u8 {
    out.clearRetainingCapacity();
    for (prompt.entries.items, 0..) |entry, i| {
        if (prompt.selected == i) try out.append(testing.allocator, '>');
        try out.appendSlice(testing.allocator, entry.name);
        if (entry.is_dir) try out.append(testing.allocator, '/');
        try out.append(testing.allocator, ' ');
    }
    return out.items;
}

test "path prompt lists the input's folder and goes into folders" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "src/sub");
    try tmp.dir.createDirPath(io, "Docs");
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "" });
    const root = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/", .{tmp.sub_path});
    defer testing.allocator.free(root);

    var prompt: PathPrompt = .init(testing.allocator, io);
    defer prompt.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);

    try prompt.show(" Open File ", root, .files);
    // Folders first, ignoring case; hidden entries left out.
    try testing.expectEqualStrings("../ Docs/ src/ build.zig ", try entryNames(&prompt, &out));
    _ = try prompt.handleKey(.{ .codepoint = 's', .text = "s" });
    try testing.expectEqualStrings("src/ ", try entryNames(&prompt, &out));
    _ = try prompt.handleKey(.{ .codepoint = Key.down });
    try testing.expectEqual(Action.none, try prompt.handleKey(.{ .codepoint = Key.enter }));
    try testing.expect(std.mem.endsWith(u8, prompt.input.value(), "/src/"));
    try testing.expectEqualStrings("../ sub/ main.zig ", try entryNames(&prompt, &out));
    // Up from the first entry goes back to the input.
    _ = try prompt.handleKey(.{ .codepoint = Key.down });
    _ = try prompt.handleKey(.{ .codepoint = Key.up });
    try testing.expectEqual(null, prompt.selected);
    // A file is taken and accepted.
    for (0..3) |_| _ = try prompt.handleKey(.{ .codepoint = Key.down });
    try testing.expectEqual(Action.accept, try prompt.handleKey(.{ .codepoint = Key.enter }));
    try testing.expect(std.mem.endsWith(u8, prompt.path(), "/src/main.zig"));
    // ".." goes up.
    _ = try prompt.input.setText(root);
    _ = try prompt.handleKey(.{ .codepoint = 's', .text = "s" });
    _ = try prompt.handleKey(.{ .codepoint = 'r', .text = "r" });
    _ = try prompt.handleKey(.{ .codepoint = 'c', .text = "c" });
    _ = try prompt.handleKey(.{ .codepoint = '/', .text = "/" });
    _ = try prompt.handleKey(.{ .codepoint = Key.down });
    _ = try prompt.handleKey(.{ .codepoint = Key.enter });
    try testing.expectEqualStrings(root, prompt.input.value());

    // Open Folder lists folders only; a typed '.' shows hidden ones.
    try prompt.show(" Open Folder ", root, .folders);
    try testing.expectEqualStrings("../ Docs/ src/ ", try entryNames(&prompt, &out));
    _ = try prompt.handleKey(.{ .codepoint = '.', .text = "." });
    try testing.expectEqualStrings(".git/ ", try entryNames(&prompt, &out));
    // Enter without a chosen entry accepts the input.
    _ = try prompt.handleKey(.{ .codepoint = Key.backspace });
    try testing.expectEqual(Action.accept, try prompt.handleKey(.{ .codepoint = Key.enter }));
}
