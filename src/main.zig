//! zedit: a terminal IDE for Zig.
//!
//! Usage: zedit [folder]   (defaults to the current folder)

const std = @import("std");
const vaxis = @import("vaxis");
const App = @import("App.zig");
const Theme = @import("theme.zig").Theme;

/// Restores the terminal before printing a panic message.
pub const panic = vaxis.Panic;

/// libvaxis logs to stderr, which would draw over the UI.
pub const std_options: std.Options = .{
    .log_scope_levels = &.{
        .{ .scope = .vaxis, .level = .warn },
    },
};

const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    /// Allocated with the paste allocator; freed after handling.
    paste: []const u8,
    /// Posted by the build runner when it has new output or has finished.
    build_update,
};

fn wakeLoop(context: ?*anyopaque) void {
    const loop: *vaxis.Loop(Event) = @ptrCast(@alignCast(context.?));
    // If the queue is full the main loop is busy anyway and will poll.
    _ = loop.tryPostEvent(.build_update) catch {};
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    // Before raw mode, so start-up errors print normally.
    var app = try App.init(gpa, io);
    defer app.deinit();
    app.home_dir = init.environ_map.get(if (@import("builtin").os.tag == .windows) "USERPROFILE" else "HOME") orelse "";
    app.data_home = init.environ_map.get("XDG_DATA_HOME");
    app.tz_env = init.environ_map.get("TZ");
    try app.loadSettings(init.environ_map.get("XDG_CONFIG_HOME"), if (app.home_dir.len > 0) app.home_dir else null);
    // Reported once the terminal is back to normal.
    var settings_error: ?anyerror = null;
    defer if (settings_error) |err| std.debug.print("zedit: saving the settings to {s} failed: {s}\n", .{ app.settings_path orelse "", @errorName(err) });
    // As LiteIDE's arguments: folders go to the folder view, files open.
    for (args[1..]) |arg| {
        const stat = std.Io.Dir.cwd().statFile(io, arg, .{}) catch |err| {
            std.debug.print("zedit: {s}: {s}\n", .{ arg, @errorName(err) });
            return;
        };
        if (stat.kind == .directory) {
            if (!try app.openFolder(arg)) {
                std.debug.print("zedit: {s}: {s}\n", .{ arg, app.path_prompt.message.items });
                return;
            }
        } else if (!try app.openFile(arg)) {
            return;
        }
    }

    var tty_buffer: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buffer);
    defer tty.deinit();

    var vx = try vaxis.init(io, gpa, init.environ_map, .{});
    defer vx.deinit(gpa, tty.writer());

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();
    app.runner.waker = .{ .context = &loop, .wake = wakeLoop };
    app.file_search.waker = .{ .context = &loop, .wake = wakeLoop };
    app.quick_open.finder.waker = .{ .context = &loop, .wake = wakeLoop };
    app.watcher.waker = .{ .context = &loop, .wake = wakeLoop };
    app.backup.waker = .{ .context = &loop, .wake = wakeLoop };
    app.build_menu.lister.waker = .{ .context = &loop, .wake = wakeLoop };
    for (&app.lsp_clients.values) |*client| client.waker = .{ .context = &loop, .wake = wakeLoop };
    app.search_panel.setClipboard(&app.clipboard);
    app.find.setClipboard(&app.clipboard);
    app.quick_open.setClipboard(&app.clipboard);
    app.path_prompt.setClipboard(&app.clipboard);
    app.build_menu.setClipboard(&app.clipboard);
    app.options_dialog.setClipboard(&app.clipboard);
    app.input_dialog.setClipboard(&app.clipboard);
    defer app.shutdown();
    app.afterEvent();

    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    // Terminals that do not report their size in band (mode 2048) are
    // asked for it on SIGWINCH.
    const signal_resize = !vx.state.in_band_resize;
    if (signal_resize) try loop.installResizeHandler();
    defer if (signal_resize) loop.uninstallResizeHandler();

    // Pastes arrive as one event, so newlines in them are not Enter presses.
    vx.setPasteAllocator(gpa);
    try vx.setBracketedPaste(tty.writer(), true);
    // Clicks, drags and the wheel; terminals select text with Shift held.
    try vx.setMouseMode(tty.writer(), true);

    app.setBaseTheme(Theme.select(vx.caps));
    app.configureEditors(&app.clipboard, vx.caps.unicode);
    app.output.width_method = vx.caps.unicode;
    app.find.find_field.width_method = vx.caps.unicode;
    app.find.replace_field.width_method = vx.caps.unicode;
    app.quick_open.input.width_method = vx.caps.unicode;
    app.quick_open.width_method = vx.caps.unicode;
    app.path_prompt.input.width_method = vx.caps.unicode;
    app.options_dialog.input.width_method = vx.caps.unicode;
    app.input_dialog.input.width_method = vx.caps.unicode;
    app.search_panel.setWidthMethod(vx.caps.unicode);

    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    while (!app.should_quit) {
        switch (try loop.nextEvent()) {
            .key_press => |key| app.handleKey(key),
            .mouse => |m| if (!app.handleMouse(m)) continue,
            .winsize => |size| try vx.resize(gpa, tty.writer(), size),
            .paste => |text| {
                defer gpa.free(text);
                app.handlePaste(text);
            },
            .build_update => {},
        }
        app.pollBuild();
        if (app.clipboard.system_pending) {
            app.clipboard.system_pending = false;
            // OSC 52; terminals that do not support it ignore it.
            try vx.copyToSystemClipboard(tty.writer(), app.clipboard.text.items, gpa);
        }

        _ = frame_arena.reset(.retain_capacity);
        const win = vx.window();
        win.clear();
        try app.draw(win, frame_arena.allocator());
        try vx.render(tty.writer());
    }
    app.saveSettings() catch |err| {
        settings_error = err;
    };
}

test {
    _ = @import("Rope.zig");
    _ = @import("text_layout.zig");
    _ = @import("Editor.zig");
    _ = @import("file_save.zig");
    _ = @import("diagnostics.zig");
    _ = @import("syntax.zig");
    _ = @import("Clipboard.zig");
    _ = @import("UndoStack.zig");
    _ = @import("Regex.zig");
    _ = @import("search.zig");
    _ = @import("lsp_text.zig");
    _ = @import("ColorScheme.zig");
    _ = @import("mouse.zig");
    _ = @import("ContextMenu.zig");
    _ = @import("FileOps.zig");
    _ = @import("InputDialog.zig");
    _ = @import("file_icons.zig");
    _ = @import("wrap.zig");
    _ = @import("Backup.zig");
    _ = @import("menu_box.zig");
    _ = @import("BuildMenu.zig");
    _ = @import("LspClient.zig");
    _ = @import("Completion.zig");
    _ = @import("MenuBar.zig");
    _ = @import("Keymap.zig");
    _ = @import("Settings.zig");
    _ = @import("OptionsDialog.zig");
    _ = @import("LineEdit.zig");
    _ = @import("FindPanel.zig");
    _ = @import("QuickOpen.zig");
    _ = @import("FileSearch.zig");
    _ = @import("SearchPanel.zig");
    _ = @import("FileTree.zig");
    _ = @import("PathPrompt.zig");
    _ = @import("FileFinder.zig");
    _ = @import("FileWatcher.zig");
}
