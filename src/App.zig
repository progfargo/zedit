//! Owns the panels, routes input to the focused one, handles global
//! shortcuts, and lays out the screen:
//!
//!   ╭ Files ──╮╭ src/main.zig ─────────────╮
//!   │         ││                           │
//!   ╰─────────╯╰───────────────────────────╯
//!   ╭ Output ──────────────────────────────╮
//!   ╰──────────────────────────────────────╯
//!    status bar

const std = @import("std");
const vaxis = @import("vaxis");
const Editor = @import("Editor.zig");
const FileTree = @import("FileTree.zig");
const OutputPanel = @import("OutputPanel.zig");
const theme_module = @import("theme.zig");
const text_layout = @import("text_layout.zig");
const Theme = theme_module.Theme;
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const App = @This();

allocator: Allocator,
io: std.Io,

tree: FileTree,
editor: Editor,
output: OutputPanel,

/// Replaced by main.zig once the terminal's capabilities are known.
theme: Theme = theme_module.basic16,

focus: Focus = .tree,
should_quit: bool = false,
/// Set by the first Ctrl+Q with unsaved changes; a second one quits.
quit_confirmation_pending: bool = false,

pub const Focus = enum {
    tree,
    editor,
    output,

    fn next(focus: Focus) Focus {
        return switch (focus) {
            .tree => .editor,
            .editor => .output,
            .output => .tree,
        };
    }
};

pub fn init(allocator: Allocator, io: std.Io, root_path: []const u8) !App {
    var tree = try FileTree.init(allocator, io, root_path);
    errdefer tree.deinit();
    var editor = try Editor.init(allocator);
    errdefer editor.deinit();

    var app: App = .{
        .allocator = allocator,
        .io = io,
        .tree = tree,
        .editor = editor,
        .output = OutputPanel.init(allocator),
    };
    app.output.print(.info, "Choose a file in the tree and press Enter.", .{});
    return app;
}

pub fn deinit(self: *App) void {
    self.tree.deinit();
    self.editor.deinit();
    self.output.deinit();
    self.* = undefined;
}

/// Errors are reported in the output panel; the program keeps running.
pub fn handleKey(self: *App, key: Key) void {
    self.dispatchKey(key) catch |err| {
        self.output.print(.err, "Error: {s}", .{@errorName(err)});
    };
}

pub fn handlePaste(self: *App, text: []const u8) void {
    if (self.focus != .editor) return;
    self.quit_confirmation_pending = false;
    self.editor.paste(text) catch |err| {
        self.output.print(.err, "Paste failed: {s}", .{@errorName(err)});
    };
}

fn dispatchKey(self: *App, key: Key) !void {
    if (key.matches('q', .{ .ctrl = true })) return self.requestQuit();
    if (key.matches('s', .{ .ctrl = true })) return self.save();
    if (key.matches(Key.f6, .{})) {
        self.focus = self.focus.next();
        return;
    }

    self.quit_confirmation_pending = false;

    switch (self.focus) {
        .tree => switch (try self.tree.handleKey(self.io, key)) {
            .none => {},
            .open_file => |path| try self.openFile(path),
        },
        .editor => try self.editor.handleKey(key),
        .output => self.output.handleKey(key),
    }
}

fn openFile(self: *App, path: []const u8) !void {
    if (self.editor.modified) {
        self.output.print(.warning, "{s} has unsaved changes. Save it first (Ctrl+S).", .{self.editor.displayName()});
        return;
    }
    try self.editor.open(self.io, path);
    self.focus = .editor;
    self.output.print(.info, "Opened {s} ({d} lines, {s}, {s})", .{
        path,
        self.editor.rope.lineCount(),
        self.editor.line_ending.name(),
        self.editor.indent.name(),
    });
}

fn save(self: *App) !void {
    if (self.editor.path == null) {
        self.output.print(.warning, "Nothing to save: open a file first.", .{});
        return;
    }
    try self.editor.save(self.io);
    self.output.print(.success, "Saved {s}", .{self.editor.displayName()});
}

fn requestQuit(self: *App) void {
    if (self.editor.modified and !self.quit_confirmation_pending) {
        self.quit_confirmation_pending = true;
        self.output.print(.warning, "Unsaved changes! Press Ctrl+Q again to quit without saving.", .{});
        return;
    }
    self.should_quit = true;
}

/// `arena` is reset after the frame is rendered.
pub fn draw(self: *App, win: vaxis.Window, arena: Allocator) !void {
    win.hideCursor();

    const status_height: u16 = 1;
    const output_height: u16 = @min(10, win.height / 4);
    const main_height: u16 = win.height -| (output_height + status_height);
    const tree_width: u16 = @min(32, win.width / 4);
    const editor_width: u16 = win.width -| tree_width;

    const tree_win = self.panel(win, 0, 0, tree_width, main_height, " Files ", .tree);
    self.tree.draw(tree_win, self.theme, self.focus == .tree);

    const editor_title = try std.fmt.allocPrint(arena, " {s}{s} ", .{
        self.editor.displayName(),
        if (self.editor.modified) " [+]" else "",
    });
    const editor_win = self.panel(win, tree_width, 0, editor_width, main_height, try text_layout.sanitize(arena, editor_title), .editor);
    try self.editor.draw(editor_win, arena, self.theme, self.focus == .editor);

    const output_win = self.panel(win, 0, main_height, win.width, output_height, " Output ", .output);
    self.output.draw(output_win, self.theme);

    try self.drawStatusBar(win.child(.{ .y_off = win.height -| 1, .height = 1 }), arena);
}

/// Draws a bordered panel with a title in its top border; returns the inner
/// window.
fn panel(self: *App, parent: vaxis.Window, x: u16, y: u16, width: u16, height: u16, title: []const u8, owner: Focus) vaxis.Window {
    const style = if (self.focus == owner) self.theme.border_focused else self.theme.border;
    const inner = parent.child(.{
        .x_off = x,
        .y_off = y,
        .width = width,
        .height = height,
        .border = .{ .where = .all, .style = style },
    });
    const top_row = parent.child(.{ .x_off = x, .y_off = y, .width = width -| 2, .height = 1 });
    _ = top_row.printSegment(.{ .text = title, .style = style }, .{ .col_offset = 2, .wrap = .none });
    return inner;
}

fn drawStatusBar(self: *App, win: vaxis.Window, arena: Allocator) !void {
    win.fill(.{ .style = self.theme.status_bar });

    const left = try std.fmt.allocPrint(arena, " zedit  Ln {d}, Col {d}  {s}  {s}", .{
        self.editor.row + 1,
        try self.editor.cursorColumn() + 1,
        self.editor.line_ending.name(),
        self.editor.indent.name(),
    });
    _ = win.printSegment(.{ .text = left, .style = self.theme.status_bar }, .{ .wrap = .none });

    const hints = "F6 panel  Ctrl+S save  Ctrl+Q quit ";
    const hints_width: u16 = @intCast(hints.len);
    if (win.width > hints_width + left.len) {
        _ = win.printSegment(.{ .text = hints, .style = self.theme.status_bar }, .{
            .col_offset = win.width - hints_width,
            .wrap = .none,
        });
    }
}
