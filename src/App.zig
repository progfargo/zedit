//! Owns the panels, routes input to the focused one, handles global
//! shortcuts, runs build commands, and lays out the screen:
//!
//!   ╭ Files ──╮╭ src/main.zig ─────────────╮
//!   │         ││                           │
//!   │         │╰───────────────────────────╯
//!   │         │╭ Output ───────────────────╮
//!   ╰─────────╯╰───────────────────────────╯
//!    status bar
//!
//! As in LiteIDE, the side panel takes the full height and the output panel
//! sits under the editor.

const std = @import("std");
const vaxis = @import("vaxis");
const Editor = @import("Editor.zig");
const FileTree = @import("FileTree.zig");
const OutputPanel = @import("OutputPanel.zig");
const BuildRunner = @import("BuildRunner.zig");
const Clipboard = @import("Clipboard.zig");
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
runner: BuildRunner,
clipboard: Clipboard,

/// Replaced by main.zig once the terminal's capabilities are known.
theme: Theme = theme_module.basic16,

focus: Focus = .tree,
should_quit: bool = false,
/// Set by the first Ctrl+Q while there are unsaved changes or a running
/// build; a second Ctrl+Q quits.
quit_confirmation_pending: bool = false,

build_command: BuildRunner.Command = .build,
/// Started once the running command has stopped (LiteIDE's "killold").
queued_command: ?BuildRunner.Command = null,
build_started: std.Io.Timestamp = undefined,
/// Scratch buffer for output collected from the runner.
build_output: std.ArrayList(u8) = .empty,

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
        .runner = BuildRunner.init(allocator, io),
        .clipboard = Clipboard.init(allocator),
    };
    app.output.print(.info, "Choose a file in the tree and press Enter. Ctrl+B builds, Ctrl+R runs, Ctrl+T tests.", .{});
    return app;
}

pub fn deinit(self: *App) void {
    self.runner.deinit();
    self.tree.deinit();
    self.editor.deinit();
    self.output.deinit();
    self.clipboard.deinit();
    self.build_output.deinit(self.allocator);
    self.* = undefined;
}

/// Stops a running build. Call before the event loop stops, since the
/// runner wakes the loop.
pub fn shutdown(self: *App) void {
    self.runner.shutdown();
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
    self.quit_confirmation_pending = false;

    if (key.matches('s', .{ .ctrl = true })) return self.save();
    // LiteIDE gosrc.xml: Build "Ctrl+B;F7", BuildAndRun "Ctrl+R;Ctrl+F7"
    // (killold), Test "Ctrl+T". Stop has no default key there.
    if (key.matches('b', .{ .ctrl = true }) or key.matches(Key.f7, .{})) return self.startBuild(.build);
    if (key.matches('r', .{ .ctrl = true }) or key.matches(Key.f7, .{ .ctrl = true })) return self.startBuild(.run);
    if (key.matches('t', .{ .ctrl = true })) return self.startBuild(.@"test");
    if (key.matches(Key.f8, .{})) return self.stopBuild();
    if (key.matches(Key.f4, .{})) return self.jumpToProblem(true);
    if (key.matches(Key.f4, .{ .shift = true })) return self.jumpToProblem(false);
    if (key.matches(Key.f6, .{})) {
        self.focus = self.focus.next();
        return;
    }

    switch (self.focus) {
        .tree => switch (try self.tree.handleKey(self.io, key)) {
            .none => {},
            .open_file => |path| try self.openFile(path),
        },
        .editor => try self.editor.handleKey(key),
        .output => switch (try self.output.handleKey(key)) {
            .none => {},
            .jump => |location| try self.jumpTo(location),
            .send_input => |line| try self.runner.writeInput(line),
            .close_input => {
                self.runner.closeInput();
                self.output.setInputEnabled(false);
            },
        },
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
    if (!self.quit_confirmation_pending) {
        if (self.editor.modified) {
            self.quit_confirmation_pending = true;
            self.output.print(.warning, "Unsaved changes! Press Ctrl+Q again to quit without saving.", .{});
            return;
        }
        if (self.runner.running) {
            self.quit_confirmation_pending = true;
            self.output.print(.warning, "zig build is running. Press Ctrl+Q again to stop it and quit.", .{});
            return;
        }
    }
    self.should_quit = true;
}

// ---------------------------------------------------------------------------
// Building
// ---------------------------------------------------------------------------

/// Follows LiteIDE's LiteBuild::execBuildAction: the output is cleared
/// first; if a command is running, `run` (BuildAndRun, killold) stops it and
/// starts afterwards, the others refuse.
fn startBuild(self: *App, command: BuildRunner.Command) !void {
    self.output.clear();
    if (self.runner.running) {
        if (command != .run) {
            self.output.print(.err, "A process is currently running.  Stop the current action first.", .{});
            return;
        }
        self.output.print(.info, "Killing current process...", .{});
        self.queued_command = command;
        _ = try self.runner.stop();
        return;
    }
    try self.launch(command);
}

fn launch(self: *App, command: BuildRunner.Command) !void {
    // Build what is on screen, not what was last saved.
    if (self.editor.modified and self.editor.path != null) try self.save();

    self.output.print(.command, "$ {s}", .{commandLine(command)});
    self.runner.start(command, self.tree.root.path) catch |err| {
        self.output.print(.err, "Could not start zig: {s}", .{@errorName(err)});
        return;
    };
    self.build_command = command;
    self.build_started = std.Io.Timestamp.now(self.io, .awake);
    self.output.setInputEnabled(self.runner.stdin != null);
}

fn stopBuild(self: *App) !void {
    self.queued_command = null;
    if (try self.runner.stop()) self.output.print(.warning, "Stopping...", .{});
}

fn commandLine(command: BuildRunner.Command) []const u8 {
    return switch (command) {
        .build => "zig build",
        .run => "zig build run",
        .@"test" => "zig build test",
    };
}

/// Moves finished output from the runner to the output panel. Called on every
/// pass through the main loop.
pub fn pollBuild(self: *App) void {
    self.pollBuildOrFail() catch |err| {
        self.output.print(.err, "Error: {s}", .{@errorName(err)});
    };
}

fn pollBuildOrFail(self: *App) !void {
    if (!self.runner.running) return;
    self.build_output.clearRetainingCapacity();
    const result = try self.runner.poll(&self.build_output);
    try self.output.appendOutput(self.build_output.items);
    const finished = result orelse return;

    try self.output.flushOutput();
    self.output.setInputEnabled(false);

    const elapsed_ms = self.build_started.untilNow(self.io, .awake).toMilliseconds();
    const seconds = @as(f64, @floatFromInt(elapsed_ms)) / 1000.0;
    const name = commandLine(self.build_command);
    switch (finished) {
        .term => |term| {
            if (term.success()) {
                self.output.print(.success, "{s} finished in {d:.2}s", .{ name, seconds });
            } else {
                self.output.print(.err, "{s} {f} after {d:.2}s", .{ name, term, seconds });
            }
        },
        .wait_failed => |err| self.output.print(.err, "{s}: waiting for the process failed: {s}", .{ name, @errorName(err) }),
    }

    if (self.queued_command) |command| {
        self.queued_command = null;
        try self.launch(command);
    }
}

fn jumpToProblem(self: *App, forward: bool) !void {
    const location = self.output.nextProblem(forward) orelse {
        self.output.print(.info, "No errors or warnings in the output.", .{});
        return;
    };
    try self.jumpTo(location);
}

/// Opens the file of a compiler location and puts the cursor there.
fn jumpTo(self: *App, location: OutputPanel.Location) !void {
    // Compiler paths are relative to the directory zig ran in, which is the
    // tree root.
    const root = self.tree.root.path;
    const path = if (std.fs.path.isAbsolute(location.path) or std.mem.eql(u8, root, "."))
        try self.allocator.dupe(u8, location.path)
    else
        try std.fs.path.join(self.allocator, &.{ root, location.path });
    defer self.allocator.free(path);

    const already_open = if (self.editor.path) |open_path| try self.samePath(open_path, path) else false;
    if (!already_open) {
        if (self.editor.modified) {
            self.output.print(.warning, "{s} has unsaved changes. Save it first (Ctrl+S).", .{self.editor.displayName()});
            return;
        }
        try self.editor.open(self.io, path);
    }
    try self.editor.goTo(location.line - 1, location.column - 1);
    self.focus = .editor;
}

/// Whether two paths name the same file, comparing resolved paths.
fn samePath(self: *App, a: []const u8, b: []const u8) !bool {
    if (std.mem.eql(u8, a, b)) return true;
    const cwd = std.Io.Dir.cwd();
    const real_a = cwd.realPathFileAlloc(self.io, a, self.allocator) catch return false;
    defer self.allocator.free(real_a);
    const real_b = cwd.realPathFileAlloc(self.io, b, self.allocator) catch return false;
    defer self.allocator.free(real_b);
    return std.mem.eql(u8, real_a, real_b);
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

/// `arena` is reset after the frame is rendered.
pub fn draw(self: *App, win: vaxis.Window, arena: Allocator) !void {
    win.hideCursor();

    const status_height: u16 = 1;
    const content_height: u16 = win.height -| status_height;
    const output_height: u16 = @min(12, content_height / 3);
    const editor_height: u16 = content_height -| output_height;
    const tree_width: u16 = @min(32, win.width / 4);
    const editor_width: u16 = win.width -| tree_width;

    const tree_win = self.panel(win, 0, 0, tree_width, content_height, " Files ", .tree);
    self.tree.draw(tree_win, self.theme, self.focus == .tree);

    const editor_title = try std.fmt.allocPrint(arena, " {s}{s} ", .{
        self.editor.displayName(),
        if (self.editor.modified) " [+]" else "",
    });
    const editor_win = self.panel(win, tree_width, 0, editor_width, editor_height, try text_layout.sanitize(arena, editor_title), .editor);
    try self.editor.draw(editor_win, arena, self.theme, self.focus == .editor);

    const output_title = if (self.runner.running)
        try std.fmt.allocPrint(arena, " Output: {s} (running, F8 stops) ", .{commandLine(self.build_command)})
    else
        " Output ";
    const output_win = self.panel(win, tree_width, editor_height, editor_width, output_height, output_title, .output);
    self.output.draw(output_win, self.theme, self.focus == .output);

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

    // Longest hint list that fits.
    const hint_options = [_][]const u8{
        "^B/F7 build  ^R build+run  ^T test  F8 stop  F4 next error  F6 panel  ^S save  ^Q quit ",
        "^B build  ^R build+run  ^T test  F8 stop  F6 panel  ^S save  ^Q quit ",
        "^B/^R/^T build/run/test  F6 panel  ^Q quit ",
    };
    for (hint_options) |hints| {
        if (win.width >= left.len + hints.len + 2) {
            _ = win.printSegment(.{ .text = hints, .style = self.theme.status_bar }, .{
                .col_offset = @intCast(win.width - hints.len),
                .wrap = .none,
            });
            break;
        }
    }
}
