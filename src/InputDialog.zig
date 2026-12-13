//! A small modal dialog with one text field: the folder view's Create File
//! and Create Folder dialogs (CreateFileDialog, CreateDirDialog) and the
//! rename dialogs (QInputDialog::getText).
//!
//! Keys: the field's editing keys, Enter presses the default button (the
//! first) or the focused one, Tab and Shift+Tab move between the field and
//! the buttons, Left and Right between the buttons, Escape cancels. The
//! mouse clicks the buttons and edits the field.

const std = @import("std");
const vaxis = @import("vaxis");
const LineEdit = @import("LineEdit.zig");
const Clipboard = @import("Clipboard.zig");
const Theme = @import("theme.zig").Theme;
const wrap = @import("wrap.zig");
const text_layout = @import("text_layout.zig");
const mouse = @import("mouse.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const InputDialog = @This();

pub const Purpose = enum {
    new_file,
    new_folder,
    rename_file,
    rename_folder,
};

pub const Action = union(enum) {
    none,
    cancel,
    /// The index of the button pressed.
    button: usize,
};

allocator: Allocator,
visible: bool = false,
purpose: Purpose = .new_file,
/// The folder for a new item, or the item to rename; owned.
target: std.ArrayList(u8) = .empty,
title: []const u8 = "",
/// "Directory:" and the folder, shown above the field when set; owned.
directory: std.ArrayList(u8) = .empty,
field_label: []const u8 = "",
input: LineEdit,
buttons: []const []const u8 = &.{},
/// Null while the field has the focus.
button: ?usize = null,
hits: mouse.Hits(Part, 8) = .{},
/// Where the box was drawn last.
rect: mouse.Rect = .{},

const Part = union(enum) { button: usize };

pub fn init(allocator: Allocator) InputDialog {
    return .{ .allocator = allocator, .input = .init(allocator) };
}

pub fn deinit(self: *InputDialog) void {
    self.target.deinit(self.allocator);
    self.directory.deinit(self.allocator);
    self.input.deinit();
}

pub fn setClipboard(self: *InputDialog, clipboard: *Clipboard) void {
    self.input.clipboard = clipboard;
}

/// Opens the dialog for `purpose` on `target`: the folder that gets the
/// new item, or the item to rename, whose name fills the field selected.
pub fn show(self: *InputDialog, purpose: Purpose, target: []const u8) Allocator.Error!void {
    self.purpose = purpose;
    self.target.clearRetainingCapacity();
    try self.target.appendSlice(self.allocator, target);
    self.directory.clearRetainingCapacity();
    self.button = null;
    switch (purpose) {
        .new_file => {
            self.title = "Create File";
            self.field_label = "File Name:";
            self.buttons = &.{ "Create", "Create and Edit", "Cancel" };
            try self.directory.appendSlice(self.allocator, target);
            _ = try self.input.setText("");
        },
        .new_folder => {
            self.title = "Create Folder";
            self.field_label = "Dir Name:";
            self.buttons = &.{ "Create", "Cancel" };
            try self.directory.appendSlice(self.allocator, target);
            _ = try self.input.setText("");
        },
        .rename_file, .rename_folder => {
            self.title = if (purpose == .rename_file) "Rename File" else "Rename Folder";
            self.field_label = if (purpose == .rename_file) "New Name:" else "Folder Name";
            self.buttons = &.{ "OK", "Cancel" };
            _ = try self.input.setText(std.fs.path.basename(target));
            self.input.selectAll();
        },
    }
    self.visible = true;
}

pub fn hide(self: *InputDialog) void {
    self.visible = false;
}

pub fn value(self: InputDialog) []const u8 {
    return self.input.value();
}

/// The index of the Cancel button.
fn cancelIndex(self: InputDialog) usize {
    return self.buttons.len - 1;
}

fn press(self: *InputDialog, index: usize) Action {
    if (index == self.cancelIndex()) return .cancel;
    return .{ .button = index };
}

pub fn handleKey(self: *InputDialog, key: Key) !Action {
    if (key.matches(Key.escape, .{})) return .cancel;
    if (key.codepoint == Key.enter or key.codepoint == Key.kp_enter) {
        return self.press(self.button orelse 0);
    }
    if (key.matches(Key.tab, .{})) {
        self.button = if (self.button) |b| (if (b + 1 < self.buttons.len) b + 1 else null) else 0;
        return .none;
    }
    if (key.matches(Key.tab, .{ .shift = true })) {
        self.button = if (self.button) |b| (if (b > 0) b - 1 else null) else self.buttons.len - 1;
        return .none;
    }
    if (self.button) |b| {
        if (key.matchesAny(&.{ Key.left, Key.kp_left }, .{}) and b > 0) self.button = b - 1;
        if (key.matchesAny(&.{ Key.right, Key.kp_right }, .{}) and b + 1 < self.buttons.len) self.button = b + 1;
        if (key.matches(Key.space, .{})) return self.press(b);
        return .none;
    }
    _ = try self.input.handleKey(key);
    return .none;
}

pub fn paste(self: *InputDialog, text: []const u8) !void {
    if (self.button == null) _ = try self.input.insert(text);
}

/// A modal dialog: events outside it do nothing.
pub fn handleMouse(self: *InputDialog, e: mouse.Event, dragging: bool) Action {
    if (dragging and e.kind == .drag) {
        if (self.button == null) self.input.mouseDrag(e);
        return .none;
    }
    if (e.kind == .release and e.button == .left) {
        if (self.hits.at(e)) |part| switch (part) {
            .button => |index| if (self.button == index) return self.press(index),
        };
        return .none;
    }
    if (e.kind != .press) return .none;
    if (self.input.mousePress(e)) {
        self.button = null;
        return .none;
    }
    // QPushButton: pressed on the press, clicked on the release over it.
    if (self.hits.at(e)) |part| switch (part) {
        .button => |index| if (e.button == .left) {
            self.button = index;
        },
    };
    return .none;
}

pub fn draw(self: *InputDialog, area: vaxis.Window, theme: Theme, arena: Allocator) !void {
    self.hits.clear();
    const width: u16 = @min(area.width, @max(@as(u16, 40), @min(area.width -| 4, 70)));
    if (width < 20) return;
    const label_width: u16 = 12;
    // A long directory wraps under itself; the buttons take as many rows
    // as they need.
    const directory = try text_layout.sanitize(arena, self.directory.items);
    const directory_rows: u16 = if (directory.len > 0) wrap.textRows(area, directory, width -| (label_width + 4)) else 0;
    const labels = try arena.alloc([]const u8, self.buttons.len);
    const button_widths = try arena.alloc(u16, self.buttons.len);
    for (self.buttons, labels, button_widths) |label, *text, *button_width| {
        text.* = try std.fmt.allocPrint(arena, "[ {s} ]", .{label});
        button_width.* = @intCast(text.len);
    }
    const places = try arena.alloc(wrap.Place, self.buttons.len);
    const button_rows = wrap.placeButtons(places, button_widths, width -| 4, 1, true);
    const height: u16 = directory_rows + 2 + button_rows + 2;
    if (area.height < height) return;
    const x: u16 = (area.width - width) / 2;
    const y: u16 = (area.height - height) / 2;
    const box = area.child(.{
        .x_off = x,
        .y_off = y,
        .width = width,
        .height = height,
        .border = .{ .where = .all, .style = theme.border_focused },
    });
    self.rect = .of(area.child(.{ .x_off = x, .y_off = y, .width = width, .height = height }));
    box.clear();
    const title_row = area.child(.{ .x_off = x + 2, .y_off = y, .width = width -| 4, .height = 1 });
    _ = title_row.printSegment(.{ .text = try std.fmt.allocPrint(arena, " {s} ", .{self.title}), .style = theme.border_focused }, .{ .wrap = .none });

    var row: u16 = 0;
    if (directory_rows > 0) {
        _ = box.printSegment(.{ .text = "Directory:" }, .{ .row_offset = row, .col_offset = 1, .wrap = .none });
        const text = box.child(.{ .x_off = label_width + 1, .y_off = row, .width = box.width -| (label_width + 2), .height = directory_rows });
        _ = wrap.printText(text, directory, theme.line_number);
        row += directory_rows;
    }
    const field_row = box.child(.{ .y_off = row, .height = 1 });
    _ = field_row.printSegment(.{ .text = self.field_label }, .{ .col_offset = 1, .wrap = .none });
    self.input.draw(field_row.child(.{ .x_off = label_width + 1, .width = field_row.width -| (label_width + 2) }), theme, self.button == null);
    row += 2;

    // The buttons on the right, as in a QDialogButtonBox.
    const buttons = box.child(.{ .x_off = 1, .y_off = row, .width = box.width -| 2, .height = button_rows });
    for (labels, places, 0..) |text, place, i| {
        const focused = self.button == i;
        const style: vaxis.Style = if (focused) theme.selected else .{ .bold = i == 0 };
        _ = buttons.printSegment(.{ .text = text, .style = style }, .{ .row_offset = place.row, .col_offset = place.col, .wrap = .none });
        self.hits.add(.{ .x = buttons.x_off + place.col, .y = buttons.y_off + place.row, .width = @intCast(text.len), .height = 1 }, .{ .button = i });
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "Enter presses the default button and Tab reaches the others" {
    var dialog: InputDialog = .init(testing.allocator);
    defer dialog.deinit();
    try dialog.show(.new_file, "/tmp/src");
    _ = try dialog.handleKey(.{ .codepoint = 'a', .text = "a" });
    try testing.expectEqualStrings("a", dialog.value());
    try testing.expectEqual(Action{ .button = 0 }, try dialog.handleKey(.{ .codepoint = Key.enter }));
    _ = try dialog.handleKey(.{ .codepoint = Key.tab });
    _ = try dialog.handleKey(.{ .codepoint = Key.right });
    try testing.expectEqual(Action{ .button = 1 }, try dialog.handleKey(.{ .codepoint = Key.enter }));
    _ = try dialog.handleKey(.{ .codepoint = Key.right });
    try testing.expectEqual(Action.cancel, try dialog.handleKey(.{ .codepoint = Key.enter }));

    try dialog.show(.rename_file, "/tmp/src/main.zig");
    try testing.expectEqualStrings("main.zig", dialog.value());
    // The name is selected: typing replaces it.
    _ = try dialog.handleKey(.{ .codepoint = 'b', .text = "b" });
    try testing.expectEqualStrings("b", dialog.value());
}
