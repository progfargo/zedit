//! Owns the panels, routes input to the focused one, handles global
//! shortcuts, runs build commands, and lays out the screen:
//!
//!   ╭ Files ──╮╭ src/main.zig ─────────────╮
//!   │         ││                           │
//!   │         │╰───────────────────────────╯
//!   │         │╭ Find ─────────────────────╮
//!   │         │╰───────────────────────────╯
//!   │         │╭ Output ───────────────────╮
//!   ╰─────────╯╰───────────────────────────╯
//!    status bar
//!
//! As in LiteIDE, the side panel takes the full height, and the find panel
//! (while open) and the output panel sit under the editor.

const std = @import("std");
const vaxis = @import("vaxis");
const Editor = @import("Editor.zig");
const FileTree = @import("FileTree.zig");
const OutputPanel = @import("OutputPanel.zig");
const BuildRunner = @import("BuildRunner.zig");
const Clipboard = @import("Clipboard.zig");
const FindPanel = @import("FindPanel.zig");
const QuickOpen = @import("QuickOpen.zig");
const FileSearch = @import("FileSearch.zig");
const SearchPanel = @import("SearchPanel.zig");
const Regex = @import("Regex.zig");
const PathPrompt = @import("PathPrompt.zig");
const FileWatcher = @import("FileWatcher.zig");
const BuildMenu = @import("BuildMenu.zig");
const LspClient = @import("LspClient.zig");
const Completion = @import("Completion.zig");
const lsp_text = @import("lsp_text.zig");
const ColorScheme = @import("ColorScheme.zig");
const MenuBar = @import("MenuBar.zig");
const Keymap = @import("Keymap.zig");
const Settings = @import("Settings.zig");
const OptionsDialog = @import("OptionsDialog.zig");
const ContextMenu = @import("ContextMenu.zig");
const InputDialog = @import("InputDialog.zig");
const FileOps = @import("FileOps.zig");
const mouse = @import("mouse.zig");
const Backup = @import("Backup.zig");
const wrap = @import("wrap.zig");
const syntax = @import("syntax.zig");
const theme_module = @import("theme.zig");
const text_layout = @import("text_layout.zig");
const Theme = theme_module.Theme;
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const App = @This();

allocator: Allocator,
io: std.Io,

tree: FileTree,
/// The open files, in tab order; each is allocated on its own so pointers
/// to it stay valid.
editors: std.ArrayList(*Editor) = .empty,
/// The current tab; always `editors.items[current]`.
editor: *Editor,
current: usize = 0,
/// Given to every editor; set by main.zig through `configureEditors`.
editor_clipboard: ?*Clipboard = null,
editor_width_method: text_layout.WidthMethod = .wcwidth,
output: OutputPanel,
runner: BuildRunner,
clipboard: Clipboard,
find: FindPanel,
quick_open: QuickOpen,
file_search: FileSearch,
search_panel: SearchPanel,
/// What the bottom panel shows; LiteIDE's output tool windows.
bottom: Bottom = .output,
/// Where File Search starts (QDir::homePath); set by main.zig.
home_dir: []const u8 = "",
/// Scratch lists for results collected from `file_search`.
search_files: std.ArrayList([]u8) = .empty,
search_matches: std.ArrayList(FileSearch.Match) = .empty,

/// Replaced by main.zig once the terminal's capabilities are known.
theme: Theme = theme_module.basic16,

focus: Focus = .tree,
/// LiteIDE's "Hide SideBar" (Alt+0) toggles this.
tree_visible: bool = true,
should_quit: bool = false,
/// Set by the first Ctrl+Q while a build runs; a second Ctrl+Q quits.
quit_confirmation_pending: bool = false,
/// A question waiting for an answer (QMessageBox); it takes every key.
prompt: ?Prompt = null,
/// The New File / Save As popup and what it is for.
path_prompt: PathPrompt,
path_purpose: PathPurpose = .new_file,
/// Save As: the editor to save, and what to do once it is saved.
path_editor: ?*Editor = null,
path_then: Then = .none,
watcher: FileWatcher,
backup: Backup,
/// Open files changed on disk, waiting to be checked
/// (FileManager::m_changedFiles); owned.
disk_changes: std.ArrayList([]u8) = .empty,
/// "Yes to All" given while going through `disk_changes`.
reload_all: bool = false,
close_all: bool = false,
/// LiteIDE's navigation history (Alt+Left / Alt+Right).
history: std.ArrayList(Location) = .empty,
history_position: usize = 0,
/// While quitting: the next editor to ask about.
quit_next: usize = 0,

/// The build popup (Alt+B): steps and arguments.
build_menu: BuildMenu,
/// The running command and its command line as shown.
build_command: BuildCommand = .build,
build_line: std.ArrayList(u8) = .empty,
/// Started once the running command has stopped (LiteIDE's "killold").
queued_command: ?BuildCommand = null,
/// The step of a `.step` command; owned.
build_step: std.ArrayList(u8) = .empty,
/// The language servers, started when a file of their language is open.
lsp_clients: std.EnumArray(LspServer, LspClient),
/// Where Open File and Open Folder start (FileManager's m_initPath): the
/// home folder, then the folder of the file opened last or the parent of
/// the folder opened last; owned.
init_path: ?[]u8 = null,
menu_bar: MenuBar = .{},
keymap: Keymap = .default,
editor_options: Settings.EditorOptions = .{},
general_options: Settings.General = .{},
output_options: Settings.Output = .{},
language_server_options: Settings.LanguageServers = .{},
/// The palette the terminal allows; a color scheme goes on top of it
/// with 24-bit color.
base_theme: Theme = theme_module.basic16,
/// Options > Color Style; owned.
color_scheme: []u8 = &.{},
/// Where edited schemes live, next to the settings file; owned.
themes_dir: ?[]u8 = null,
options_dialog: OptionsDialog,
/// Where the settings are kept; null without a home folder. Owned.
settings_path: ?[]u8 = null,
/// Build and run arguments by project; owned.
project_args: std.ArrayList(ProjectArgs) = .empty,
/// The project whose arguments the build popup holds; owned.
build_project: ?[]u8 = null,
/// The build project's Build > Optimize mode.
build_optimize: std.builtin.Optimize = .debug,
/// The files Close All Files has yet to close; they are the first tabs.
close_all_remaining: usize = 0,
/// The tab Save All Files goes on with after a Save As.
save_all_next: usize = 0,
/// The folder the running build command runs in, which compiler paths in
/// its output are relative to; owned.
build_dir: ?[]u8 = null,
lsp_events: std.ArrayList(LspClient.Event) = .empty,
/// The code completion popup and the request behind it.
completion: Completion,
/// Counts completion requests; only the answer to the last one is used.
completion_generation: u64 = 0,
completion_pending: bool = false,
/// Where the word being completed starts, in the editor it was asked in.
completion_anchor: ?CompletionAnchor = null,
/// The anchor the popup's items were asked for.
completion_items_anchor: ?CompletionAnchor = null,
/// The cursor when the items were asked for, in the server's units.
completion_request_character: usize = 0,
/// Numbers the other language server requests; only the answer to the
/// last one of each kind is used, and only in the editor it was asked in.
lsp_generation: u64 = 0,
definition_request: ?LspRequest = null,
symbols_request: ?LspRequest = null,
signature_request: ?LspRequest = null,
/// The signature help tooltip; it goes with the next key, as a QToolTip
/// does.
signature_tip: ?SignatureTip = null,
build_started: std.Io.Timestamp = undefined,
/// Scratch buffer for output collected from the runner.
build_output: std.ArrayList(u8) = .empty,

/// The right-click menus.
context_menu: ContextMenu,
/// What the shown context menu is about.
context_target: ContextTarget = .none,
/// The folder view row the menu is for; owned.
context_path: std.ArrayList(u8) = .empty,
/// The folder view's Create File, Create Folder and rename dialogs.
input_dialog: InputDialog,
/// The folder view's Copy: the paths Paste copies; owned.
file_clipboard: std.ArrayList([]u8) = .empty,
/// A Paste going through the copied paths.
paste: ?Paste = null,
/// The path a file question is about, and the text of a message box;
/// owned.
prompt_path: std.ArrayList(u8) = .empty,
prompt_text: std.ArrayList(u8) = .empty,
/// Where the trash is looked for; set by main.zig.
data_home: ?[]const u8 = null,
/// `TZ`, for the trash's deletion dates; set by main.zig.
tz_env: ?[]const u8 = null,
/// The tabs a tab menu item closes, asking about unsaved ones in turn.
close_queue: std.ArrayList(*Editor) = .empty,

/// Where the panels were drawn last, for the mouse.
layout: Layout = .{},
tab_hits: mouse.Hits(TabHit, 128) = .{},
prompt_hits: mouse.Hits(u21, 8) = .{},
/// The last press, for double and triple clicks.
last_click: ?LastClick = null,
/// What the left button was pressed on; moves and the release go there.
drag: Drag = .none,
/// The side panel's width and the bottom panel's height when the user
/// dragged their borders.
tree_width_setting: ?u16 = null,
bottom_height_setting: ?u16 = null,

pub const Bottom = enum { output, search };

const ContextTarget = union(enum) {
    none,
    /// The folder view: a row (path and kind owned in `prompt_path`'s
    /// sibling `context_path`) or no row.
    tree: struct { kind: ?FileTree.Node.Kind, root: bool },
    tab: *Editor,
    editor,
};

const Paste = struct {
    /// Owned copies of the paths.
    sources: [][]u8,
    next: usize = 0,
    /// The folder pasted into; owned.
    dir: []u8,
    /// Keep Both All or Replace All.
    all: ?PasteAnswer = null,

    fn deinit(paste: Paste, allocator: Allocator) void {
        for (paste.sources) |source| allocator.free(source);
        allocator.free(paste.sources);
        allocator.free(paste.dir);
    }
};

const PasteAnswer = enum { keep_both, replace };

const Layout = struct {
    tree: ?mouse.Rect = null,
    editor: mouse.Rect = .{},
    tabs: mouse.Rect = .{},
    find: ?mouse.Rect = null,
    bottom: mouse.Rect = .{},
    /// The rows and columns whose drag resizes the panels.
    tree_border: ?i32 = null,
    bottom_border: i32 = 0,
    body: mouse.Rect = .{},
};

const TabHit = union(enum) {
    tab: usize,
    previous,
    next,
};

const LastClick = struct {
    time_ms: i64,
    col: i32,
    row: i32,
    button: mouse.Button,
    count: u8,
};

const Drag = enum {
    none,
    tree,
    editor,
    find,
    bottom,
    input_dialog,
    path_prompt,
    quick_open,
    completion,
    build_menu,
    options,
    tree_border,
    bottom_border,
    menu,
};

/// The language servers zedit knows; looked up on PATH.
pub const LspServer = enum {
    zls,
    clangd,

    fn forLanguage(language: syntax.Language) ?LspServer {
        return switch (language) {
            .zig => .zls,
            .c, .cpp => .clangd,
            .plain => null,
        };
    }

    fn languageName(server: LspServer) []const u8 {
        return switch (server) {
            .zls => "Zig",
            .clangd => "C and C++",
        };
    }
};

const CompletionAnchor = struct {
    editor: *Editor,
    row: usize,
    /// Byte column where the word starts.
    start: usize,
    /// After a '.'.
    member: bool,

    fn eql(a: CompletionAnchor, b: CompletionAnchor) bool {
        return a.editor == b.editor and a.row == b.row and a.start == b.start;
    }
};

/// What a build key or the build popup runs: `zig build` with a step.
const BuildCommand = enum {
    build,
    run,
    @"test",
    /// The step in `build_step`, chosen in the build popup.
    step,
};

const Prompt = union(enum) {
    /// "Save changes to <file>?" with Save, No and Cancel
    /// (EditorManager::closeEditor).
    save_changes: struct { editor: *Editor, reason: Then },
    /// "<path> already exists. Do you want to replace it?" for the path in
    /// `path_prompt`.
    replace,
    /// FileManager::checkForReload: "This file has been modified on the
    /// drive. Do you want to reload the file from disk?"
    disk_modified: *Editor,
    /// "This file has been deleted from the drive. Do you want to close the
    /// editor?"
    disk_deleted: *Editor,
    /// Help > About.
    about,
    /// Delete File, Delete Folder or Move To Trash for `prompt_path`.
    confirm_file: ContextMenu.FileAction,
    /// QMessageBox::information with `prompt_text` and OK.
    message: []const u8,
    /// Paste found `prompt_text`'s name taken in the folder.
    paste_conflict,
};

const PathPurpose = enum { new_file, save_as, open_file, open_folder };

/// EditorManager's EditLocation.
const Location = struct {
    path: []u8,
    state: Editor.ViewState,
};

/// A project's build and run arguments and optimize mode, by the folder of
/// its `build.zig`.
const ProjectArgs = struct {
    folder: []u8,
    build_args: []u8,
    run_args: []u8,
    optimize: std.builtin.Optimize = .debug,

    fn deinit(args: ProjectArgs, allocator: Allocator) void {
        allocator.free(args.folder);
        allocator.free(args.build_args);
        allocator.free(args.run_args);
    }
};

/// What a save started by closing or quitting continues with.
const Then = enum { none, close, close_all, save_all, quit, close_queue };

pub const Focus = enum {
    tree,
    editor,
    find,
    output,
};

fn nextFocus(self: App) Focus {
    return switch (self.focus) {
        .tree => .editor,
        .editor => if (self.find.visible) .find else .output,
        .find => .output,
        .output => if (self.tree_visible) .tree else .editor,
    };
}

pub fn init(allocator: Allocator, io: std.Io) !App {
    var tree = FileTree.init(allocator);
    errdefer tree.deinit();
    const editor = try allocator.create(Editor);
    errdefer allocator.destroy(editor);
    editor.* = try Editor.init(allocator);
    errdefer editor.deinit();
    var search_panel = try SearchPanel.init(allocator);
    errdefer search_panel.deinit();

    var app: App = .{
        .allocator = allocator,
        .io = io,
        .tree = tree,
        .editor = editor,
        .output = OutputPanel.init(allocator),
        .runner = BuildRunner.init(allocator, io),
        .clipboard = Clipboard.init(allocator),
        .find = FindPanel.init(allocator),
        .quick_open = QuickOpen.init(allocator, io),
        .file_search = FileSearch.init(allocator, io),
        .search_panel = search_panel,
        .path_prompt = PathPrompt.init(allocator, io),
        .watcher = FileWatcher.init(allocator, io),
        .backup = Backup.init(allocator, io),
        .build_menu = BuildMenu.init(allocator, io),
        .lsp_clients = .init(.{
            .zls = LspClient.init(allocator, io, "zls"),
            .clangd = LspClient.init(allocator, io, "clangd"),
        }),
        .completion = Completion.init(allocator),
        .options_dialog = OptionsDialog.init(allocator),
        .context_menu = ContextMenu.init(allocator),
        .input_dialog = InputDialog.init(allocator),
    };
    try app.editors.append(allocator, editor);
    app.output.print(.info, "F10 opens the menus. File > Open Folder adds a folder; Ctrl+O opens a file.", .{});
    return app;
}

pub fn deinit(self: *App) void {
    self.runner.deinit();
    self.tree.deinit();
    for (self.editors.items) |editor| {
        editor.deinit();
        self.allocator.destroy(editor);
    }
    self.editors.deinit(self.allocator);
    self.output.deinit();
    self.clipboard.deinit();
    self.find.deinit();
    self.quick_open.deinit();
    self.file_search.deinit();
    self.search_panel.deinit();
    self.path_prompt.deinit();
    self.watcher.deinit();
    self.backup.stop();
    for (self.disk_changes.items) |path| self.allocator.free(path);
    self.disk_changes.deinit(self.allocator);
    for (self.history.items) |location| self.allocator.free(location.path);
    self.history.deinit(self.allocator);
    self.search_files.deinit(self.allocator);
    self.search_matches.deinit(self.allocator);
    self.build_output.deinit(self.allocator);
    self.build_menu.deinit();
    self.build_line.deinit(self.allocator);
    self.build_step.deinit(self.allocator);
    for (&self.lsp_clients.values) |*client| client.deinit();
    for (self.lsp_events.items) |event| event.deinit(self.allocator);
    self.lsp_events.deinit(self.allocator);
    if (self.init_path) |path| self.allocator.free(path);
    if (self.build_dir) |dir| self.allocator.free(dir);
    self.completion.deinit();
    self.hideSignatureTip();
    self.options_dialog.deinit();
    if (self.settings_path) |path| self.allocator.free(path);
    if (self.themes_dir) |dir| self.allocator.free(dir);
    self.allocator.free(self.color_scheme);
    for (self.project_args.items) |args| args.deinit(self.allocator);
    self.project_args.deinit(self.allocator);
    if (self.build_project) |folder| self.allocator.free(folder);
    self.context_menu.deinit();
    self.input_dialog.deinit();
    self.clearFileClipboard();
    self.file_clipboard.deinit(self.allocator);
    if (self.paste) |paste| paste.deinit(self.allocator);
    self.prompt_path.deinit(self.allocator);
    self.prompt_text.deinit(self.allocator);
    self.context_path.deinit(self.allocator);
    self.close_queue.deinit(self.allocator);
    self.* = undefined;
}

/// Stops a running build. Call before the event loop stops, since the
/// runner wakes the loop.
pub fn shutdown(self: *App) void {
    self.runner.shutdown();
    self.build_menu.lister.shutdown();
    for (&self.lsp_clients.values) |*client| client.stop();
    self.file_search.stop();
    self.quick_open.finder.stop();
    self.watcher.stop();
    self.backup.stop();
}

/// Settings every editor gets, including ones opened later.
pub fn configureEditors(self: *App, clipboard: *Clipboard, width_method: text_layout.WidthMethod) void {
    self.editor_clipboard = clipboard;
    self.editor_width_method = width_method;
    for (self.editors.items) |editor| {
        editor.clipboard = clipboard;
        editor.width_method = width_method;
        editor.keymap = &self.keymap;
        editor.options = &self.editor_options;
    }
    self.menu_bar.keymap = &self.keymap;
}

/// Errors are reported in the output panel; the program keeps running.
pub fn handleKey(self: *App, key: Key) void {
    if (!isModifierKey(key)) self.hideSignatureTip();
    self.dispatchKey(key) catch |err| {
        self.output.print(.err, "Error: {s}", .{@errorName(err)});
    };
    self.trackNavigation();
    self.afterEvent();
}

/// Keeps the watched paths in step with the open files and the tree, and
/// goes on with changed files once no question is open. main.zig calls it
/// once at start.
pub fn afterEvent(self: *App) void {
    // The popup belongs to the editor it was opened in, while it has the
    // focus and nothing covers it.
    if (self.completion.visible) {
        const anchor = self.completion_items_anchor;
        if (self.focus != .editor or anchor == null or anchor.?.editor != self.editor or self.prompt != null or
            self.path_prompt.visible or self.quick_open.visible or self.build_menu.visible or self.menu_bar.active() or
            self.options_dialog.visible or self.context_menu.visible or self.input_dialog.visible)
        {
            self.completion.hide();
        }
    }
    self.syncLsp() catch |err| {
        self.output.print(.err, "Language server: {s}", .{@errorName(err)});
    };
    self.checkSchemeSaves() catch |err| {
        self.output.print(.err, "Color scheme: {s}", .{@errorName(err)});
    };
    self.syncWatches() catch |err| {
        self.output.print(.err, "Watching files failed: {s}", .{@errorName(err)});
    };
    self.checkDiskChanges() catch |err| {
        self.output.print(.err, "Error: {s}", .{@errorName(err)});
    };
}

pub fn handlePaste(self: *App, text: []const u8) void {
    if (self.prompt != null or self.context_menu.visible) return;
    if (self.input_dialog.visible) {
        self.input_dialog.paste(text) catch |err| {
            self.output.print(.err, "Paste failed: {s}", .{@errorName(err)});
        };
        return;
    }
    if (self.path_prompt.visible) {
        self.path_prompt.paste(text) catch |err| {
            self.output.print(.err, "Paste failed: {s}", .{@errorName(err)});
        };
        return;
    }
    self.quit_confirmation_pending = false;
    if (self.options_dialog.visible) {
        self.options_dialog.paste(text) catch |err| {
            self.output.print(.err, "Paste failed: {s}", .{@errorName(err)});
        };
        return;
    }
    if (self.build_menu.visible) {
        self.build_menu.paste(text) catch |err| {
            self.output.print(.err, "Paste failed: {s}", .{@errorName(err)});
        };
        return;
    }
    if (self.quick_open.visible) {
        const action = self.quick_open.paste(text) catch |err| {
            self.output.print(.err, "Paste failed: {s}", .{@errorName(err)});
            return;
        };
        self.quickOpenAction(action) catch |err| {
            self.output.print(.err, "Error: {s}", .{@errorName(err)});
        };
        self.afterEvent();
        return;
    }
    if (self.focus == .find) {
        self.find.paste(text) catch |err| {
            self.output.print(.err, "Paste failed: {s}", .{@errorName(err)});
        };
        return;
    }
    if (self.focus == .output and self.bottom == .search) {
        self.search_panel.paste(text) catch |err| {
            self.output.print(.err, "Paste failed: {s}", .{@errorName(err)});
        };
        return;
    }
    if (self.focus != .editor) return;
    self.hideSignatureTip();
    const version = self.editor.version;
    self.editor.paste(text) catch |err| {
        self.output.print(.err, "Paste failed: {s}", .{@errorName(err)});
    };
    self.signatureAfterChange(version) catch |err| {
        self.output.print(.err, "Language server: {s}", .{@errorName(err)});
    };
    self.trackNavigation();
    self.afterEvent();
}

fn dispatchKey(self: *App, key: Key) !void {
    if (self.prompt != null) return self.answerPrompt(key);
    // A key ends a drag, as Qt drops the mouse grab.
    self.drag = .none;
    if (self.context_menu.visible) return self.contextMenuResult(self.context_menu.handleKey(key));
    if (self.input_dialog.visible) return self.inputDialogAction(try self.input_dialog.handleKey(key));
    if (self.path_prompt.visible) {
        switch (try self.path_prompt.handleKey(key)) {
            .none => {},
            .cancel => self.cancelPath(),
            .accept => try self.acceptPath(),
        }
        return;
    }
    if (self.options_dialog.visible) return self.optionsResult(try self.options_dialog.handleKey(key));
    if (self.build_menu.visible) return self.buildMenuAction(try self.build_menu.handleKey(key));
    // The popup takes every key while it is open, as a Qt popup does.
    if (self.quick_open.visible) return self.quickOpenAction(try self.quick_open.handleKey(key));
    if (self.menu_bar.active()) {
        self.updateMenuState();
        switch (self.menu_bar.handleKey(key)) {
            .none, .close => {},
            .run => |command| try self.runCommand(command),
        }
        return;
    }
    // F10 selects the menu bar (Turbo C, Qt); Alt and a title's letter
    // opens that menu unless the focused panel uses the key.
    if (key.matches(Key.f10, .{})) {
        self.updateMenuState();
        self.menu_bar.activate();
        return;
    }
    if (MenuBar.menuForAltKey(key)) |index| if (!self.panelUsesAltKey(key)) {
        self.updateMenuState();
        self.menu_bar.open(index);
        return;
    };
    // QWidget: the Menu key and Shift+F10 ask for the context menu.
    if (key.matches(Key.f10, .{ .shift = true }) or key.matches(Key.menu, .{})) {
        if (self.completion.visible) self.completion.hide();
        return self.showKeyboardContextMenu();
    }
    // The completion popup takes its keys first (CodeCompleter's event
    // filter), Ctrl+N and Ctrl+P included.
    if (self.completion.visible and self.focus == .editor) {
        switch (self.completion.handleKey(key)) {
            .consumed => return,
            .accept => return self.acceptCompletion(),
            .close => return,
            .pass => if (key.mods.ctrl or key.mods.alt) self.completion.hide(),
        }
    }
    if (self.keymap.lookup(key, .global)) |command| {
        // Pressed again, Exit stops a running build and quits.
        if (command != .exit) self.quit_confirmation_pending = false;
        return self.runCommand(command);
    }
    self.quit_confirmation_pending = false;
    if (key.matches(Key.escape, .{}) and self.find.visible) return self.hideFind();

    switch (self.focus) {
        .tree => switch (try self.tree.handleKey(self.io, key)) {
            .none, .context_menu => {},
            .open_file => |path| _ = try self.openFile(path),
        },
        .editor => {
            if (self.keymap.lookup(key, .editor) == .code_complete) return self.completeAtCursor(true);
            const version = self.editor.version;
            try self.editor.handleKey(key);
            try self.completeAfterKey(key);
            try self.signatureAfterChange(version);
        },
        .find => try self.findAction(try self.find.handleKey(key)),
        .output => if (self.bottom == .search) try self.searchAction(try self.search_panel.handleKey(key)) else switch (try self.output.handleKey(key)) {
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

// ---------------------------------------------------------------------------
// The mouse
// ---------------------------------------------------------------------------

/// Whether moving the mouse with no button held changes anything: menus
/// follow the pointer.
fn wantsMotion(self: App) bool {
    return self.menu_bar.active() or self.context_menu.visible;
}

/// Errors are reported in the output panel. Returns false for an event
/// that changes nothing, so the screen need not be drawn again.
pub fn handleMouse(self: *App, m: vaxis.Mouse) bool {
    var e = mouse.Event.from(m);
    if (e.kind == .motion and !self.wantsMotion()) return false;
    if (e.kind == .press and !e.isWheel()) {
        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        var count: u8 = 1;
        if (self.last_click) |last| {
            if (last.button == e.button and last.col == e.col and last.row == e.row and now - last.time_ms <= mouse.double_click_ms) {
                count = last.count % 3 + 1;
            }
        }
        self.last_click = .{ .time_ms = now, .col = e.col, .row = e.row, .button = e.button, .count = count };
        e.clicks = count;
    }
    self.dispatchMouse(e) catch |err| {
        self.output.print(.err, "Error: {s}", .{@errorName(err)});
    };
    self.trackNavigation();
    self.afterEvent();
    return true;
}

fn dispatchMouse(self: *App, e: mouse.Event) !void {
    if (e.kind == .press) {
        self.hideSignatureTip();
        self.quit_confirmation_pending = false;
    }
    // Moves and the release follow the press that started them, as a Qt
    // widget grabs the mouse.
    if (self.drag != .none and (e.kind == .drag or e.kind == .release)) {
        const target = self.drag;
        if (e.kind == .release) self.drag = .none;
        return self.dragTo(target, e);
    }
    // Message boxes and dialogs are modal; popups close on a press
    // outside them, which goes nowhere else.
    if (self.prompt != null) return self.promptMouse(e);
    if (self.context_menu.visible) return self.contextMenuResult(self.context_menu.handleMouse(e));
    if (self.input_dialog.visible) {
        if (e.isPress(.left)) self.drag = .input_dialog;
        return self.inputDialogAction(self.input_dialog.handleMouse(e, false));
    }
    if (self.path_prompt.visible) {
        if (e.isPress(.left)) self.drag = .path_prompt;
        return self.pathPromptMouse(e);
    }
    if (self.options_dialog.visible) {
        if (e.isPress(.left)) self.drag = .options;
        return self.optionsMouse(e);
    }
    if (self.build_menu.visible) {
        if (e.isPress(.left)) self.drag = .build_menu;
        return self.buildMenuMouse(e);
    }
    if (self.quick_open.visible) {
        if (e.isPress(.left) and self.quick_open.containsMouse(e)) self.drag = .quick_open;
        // The press that closes the popup goes nowhere else.
        return self.quickOpenMouse(e);
    }
    if (e.kind == .press and !self.menu_bar.active()) self.updateMenuState();
    if (self.menu_bar.handleMouse(e)) |result| {
        switch (result) {
            .none, .close => {},
            .run => |command| try self.runCommand(command),
        }
        return;
    }
    if (self.completion.visible and self.focus == .editor and (e.kind == .press or (e.isWheel() and self.completion.containsMouse(e)))) {
        if (e.isPress(.left)) self.drag = .completion;
        return self.completionMouse(e);
    }
    if (e.kind == .motion or e.kind == .release or e.kind == .drag) return;

    const layout = self.layout;
    // The wheel scrolls what is under the pointer without focusing it.
    if (e.isWheel()) {
        if (layout.tree) |rect| if (e.in(rect)) {
            _ = try self.tree.handleMouse(self.io, e);
            return;
        };
        if (e.in(layout.editor)) {
            _ = try self.editor.handleMouse(e, false);
            return;
        }
        if (e.in(layout.bottom)) try self.bottomMouse(e);
        return;
    }
    // QSplitter handles: the borders between the panels.
    if (e.button == .left) {
        if (layout.tree_border) |col| if (e.col == col or e.col == col + 1) if (e.row >= layout.body.y and e.row < layout.body.y + layout.body.height - 1) {
            self.drag = .tree_border;
            return;
        };
        if ((e.row == layout.bottom_border or e.row == layout.bottom_border + 1) and e.col >= layout.editor.x and e.col < layout.editor.x + layout.editor.width) {
            self.drag = .bottom_border;
            return;
        }
    }
    if (layout.tree) |rect| if (e.in(rect)) {
        self.focus = .tree;
        if (e.button == .left) self.drag = .tree;
        switch (try self.tree.handleMouse(self.io, e)) {
            .none => {},
            .open_file => |path| _ = try self.openFile(path),
            .context_menu => |node| try self.showTreeMenu(node, e.col, e.row),
        }
        return;
    };
    if (e.in(layout.tabs)) return self.tabMouse(e);
    if (e.in(layout.editor)) {
        self.focus = .editor;
        if (!self.editor.containsMouse(e)) return;
        if (e.button == .left) self.drag = .editor;
        return self.editorMouseAction(try self.editor.handleMouse(e, false), e);
    }
    if (layout.find) |rect| if (e.in(rect)) {
        self.focus = .find;
        if (e.button == .left) self.drag = .find;
        return self.findAction(try self.find.handleMouse(e));
    };
    if (e.in(layout.bottom)) {
        self.focus = .output;
        if (e.button == .left) self.drag = .bottom;
        return self.bottomMouse(e);
    }
}

fn dragTo(self: *App, target: Drag, e: mouse.Event) !void {
    switch (target) {
        .none, .menu => {},
        .tree => _ = try self.tree.handleMouse(self.io, e),
        .editor => return self.editorMouseAction(try self.editor.handleMouse(e, true), e),
        .find => try self.findAction(try self.find.handleMouse(e)),
        .bottom => try self.bottomMouse(e),
        .input_dialog => try self.inputDialogAction(self.input_dialog.handleMouse(e, true)),
        .path_prompt => try self.pathPromptMouse(e),
        .options => try self.optionsMouse(e),
        .build_menu => try self.buildMenuMouse(e),
        .quick_open => try self.quickOpenMouse(e),
        .completion => try self.completionMouse(e),
        .tree_border => if (e.kind == .drag) {
            const body = self.layout.body;
            const width = std.math.clamp(e.col - body.x + 1, 8, @as(i32, body.width) - 20);
            if (width > 0) self.tree_width_setting = @intCast(width);
        },
        .bottom_border => if (e.kind == .drag) {
            const body = self.layout.body;
            // The status bar is the body's last row.
            const bottom_edge = body.y + @as(i32, body.height) - 1;
            const height = std.math.clamp(bottom_edge - e.row, 3, @as(i32, body.height) - 6);
            if (height > 0) self.bottom_height_setting = @intCast(height);
        },
    }
}

/// The output panel or File Search's panel.
fn bottomMouse(self: *App, e: mouse.Event) !void {
    if (self.bottom == .search) return self.searchAction(try self.search_panel.handleMouse(e));
    if (self.output.handleMouse(e)) |location| try self.jumpTo(location);
}

fn pathPromptMouse(self: *App, e: mouse.Event) !void {
    switch (try self.path_prompt.handleMouse(e)) {
        .none => {},
        .cancel => self.cancelPath(),
        .accept => try self.acceptPath(),
    }
}

fn optionsMouse(self: *App, e: mouse.Event) !void {
    try self.optionsResult(try self.options_dialog.handleMouse(e));
}

fn optionsResult(self: *App, result: OptionsDialog.Result) !void {
    switch (result) {
        .none => {},
        .close => self.options_dialog.hide(),
        .apply => |apply| {
            self.applyOptions(self.options_dialog.values);
            if (apply.close) self.options_dialog.hide();
        },
        .edit_scheme => {
            self.applyOptions(self.options_dialog.values);
            self.options_dialog.hide();
            try self.editColorScheme(self.color_scheme);
        },
    }
}

fn buildMenuMouse(self: *App, e: mouse.Event) !void {
    try self.buildMenuAction(try self.build_menu.handleMouse(e));
}

fn buildMenuAction(self: *App, build_action: BuildMenu.Action) !void {
    switch (build_action) {
        .none => {},
        .close => self.build_menu.hide(),
        .run => |step| {
            self.build_step.clearRetainingCapacity();
            try self.build_step.appendSlice(self.allocator, step);
            self.build_menu.hide();
            try self.startBuild(.step);
        },
    }
}

fn quickOpenMouse(self: *App, e: mouse.Event) !void {
    try self.quickOpenAction(try self.quick_open.handleMouse(e));
}

fn completionMouse(self: *App, e: mouse.Event) !void {
    switch (self.completion.handleMouse(e)) {
        .none => {},
        .accept => if (self.completion.visible) try self.acceptCompletion(),
        .hide => self.completion.hide(),
    }
}

fn editorMouseAction(self: *App, action: Editor.MouseAction, e: mouse.Event) !void {
    switch (action) {
        .none => {},
        .context_menu => try self.showEditorMenu(e.col, e.row),
        .go_to_definition => try self.goToDefinition(),
    }
}

fn tabMouse(self: *App, e: mouse.Event) !void {
    const hit = self.tab_hits.at(e) orelse return;
    switch (hit) {
        .previous => if (e.button == .left) self.switchTab(false),
        .next => if (e.button == .left) self.switchTab(true),
        .tab => |index| {
            if (index >= self.editors.items.len) return;
            switch (e.button) {
                .left => {
                    self.switchTo(index, true);
                    self.focus = .editor;
                },
                // EditorManager::eventFilter: the middle button closes it.
                .middle => try self.closeEditor(index),
                .right => try self.showTabMenu(self.editors.items[index], e.col, e.row),
                else => {},
            }
        },
    }
}

fn promptMouse(self: *App, e: mouse.Event) !void {
    if (!e.isPress(.left)) return;
    const letter = self.prompt_hits.at(e) orelse return;
    try self.answerPrompt(.{ .codepoint = letter, .text = null });
}

fn inputDialogAction(self: *App, action: InputDialog.Action) !void {
    switch (action) {
        .none => {},
        .cancel => self.input_dialog.hide(),
        .button => |index| try self.acceptInputDialog(index),
    }
}

// ---------------------------------------------------------------------------
// Context menus
// ---------------------------------------------------------------------------

/// Shift+F10 or the Menu key: the focused panel's context menu, at its
/// current row (QContextMenuEvent::Keyboard).
fn showKeyboardContextMenu(self: *App) !void {
    switch (self.focus) {
        .tree => {
            if (self.layout.tree == null) return;
            const rect = self.tree.rect;
            if (self.tree.rows.items.len == 0) return self.showTreeMenu(null, rect.x, rect.y);
            const node = self.tree.rows.items[self.tree.selected];
            const row = rect.y + @as(i32, @intCast(self.tree.selected -| self.tree.scroll));
            try self.showTreeMenu(node, rect.x + @as(i32, @intCast(node.depth * 2 + 2)), row);
        },
        .editor => {
            const cell = (try self.editor.screenCell(self.editor.row, self.editor.col)) orelse return self.showEditorMenu(self.layout.editor.x + 1, self.layout.editor.y + 1);
            try self.showEditorMenu(cell.x, cell.y + 1);
        },
        else => {},
    }
}

fn menuAction(id: ContextMenu.Id, label: []const u8, shortcut: []const u8, enabled: bool) ContextMenu.Item {
    return .{ .action = .{ .label = label, .id = id, .shortcut = shortcut, .enabled = enabled } };
}

fn fileItem(file_action: ContextMenu.FileAction, enabled: bool) ContextMenu.Item {
    return menuAction(.{ .file = file_action }, file_action.label(), "", enabled);
}

/// MultiFolderView::customContextMenuRequested.
fn showTreeMenu(self: *App, node: ?*FileTree.Node, x: i32, y: i32) !void {
    const a = self.context_menu.begin();
    var items: std.ArrayList(ContextMenu.Item) = .empty;
    self.context_path.clearRetainingCapacity();
    const target = node orelse {
        try items.append(a, fileItem(.open_folder, true));
        self.context_target = .{ .tree = .{ .kind = null, .root = false } };
        self.context_menu.show(items.items, x, y);
        return;
    };
    try self.context_path.appendSlice(self.allocator, target.path);
    const root = self.tree.isRoot(target);
    self.context_target = .{ .tree = .{ .kind = target.kind, .root = root } };
    const can_paste = self.file_clipboard.items.len > 0;
    // BaseFolderView::canMoveToTrash: the trash replaces Delete when there
    // is one.
    const trash = try FileOps.findTrash(self.allocator, self.io, self.data_home, if (self.home_dir.len > 0) self.home_dir else null);
    defer if (trash) |t| t.deinit(self.allocator);
    if (root) {
        try items.appendSlice(a, &.{
            fileItem(.new_file, true),
            fileItem(.new_folder, true),
            .separator,
            fileItem(.reload_folder, true),
            fileItem(.close_folder, true),
            .separator,
            fileItem(.copy, true),
            fileItem(.paste, can_paste),
            .separator,
            fileItem(.copy_path, true),
        });
    } else if (target.kind == .directory) {
        try items.appendSlice(a, &.{
            fileItem(.new_file, true),
            fileItem(.new_folder, true),
            fileItem(.rename_folder, true),
            fileItem(if (trash != null) .move_to_trash else .delete_folder, true),
            .separator,
            fileItem(.copy, true),
            fileItem(.paste, can_paste),
            .separator,
            fileItem(.copy_path, true),
        });
    } else {
        try items.appendSlice(a, &.{
            fileItem(.open_file, true),
            .separator,
            fileItem(.new_file, true),
            fileItem(.new_folder, true),
            fileItem(.rename_file, true),
            fileItem(if (trash != null) .move_to_trash else .delete_file, true),
            .separator,
            fileItem(.copy, true),
            fileItem(.paste, can_paste),
            .separator,
            fileItem(.copy_path, true),
        });
    }
    self.context_menu.show(items.items, x, y);
}

/// The first key bound to `command`, as menus show it.
fn shortcutText(self: *App, a: Allocator, command: Keymap.Command) ![]const u8 {
    const bindings = self.keymap.bindings.getPtrConst(command).slice();
    if (bindings.len == 0) return "";
    return std.fmt.allocPrint(a, "{f}", .{bindings[0]});
}

fn commandItem(self: *App, a: Allocator, command: Keymap.Command, enabled: bool) !ContextMenu.Item {
    return menuAction(.{ .command = command }, command.label(), try self.shortcutText(a, command), enabled);
}

/// LiteEditor's context menu, with the items zedit has, and the Go
/// editor's Jump to Declaration as Go to Definition.
fn showEditorMenu(self: *App, x: i32, y: i32) !void {
    const a = self.context_menu.begin();
    const has_selection = self.editor.selection() != null;
    const advanced = try a.dupe(ContextMenu.Item, &.{
        try self.commandItem(a, .duplicate, true),
        try self.commandItem(a, .copy_line, true),
        try self.commandItem(a, .delete_line, true),
        try self.commandItem(a, .cut_line, true),
        try self.commandItem(a, .move_line_up, true),
        try self.commandItem(a, .move_line_down, true),
        try self.commandItem(a, .copy_line_up, true),
        try self.commandItem(a, .copy_line_down, true),
        try self.commandItem(a, .join_lines, true),
        try self.commandItem(a, .insert_line_before, true),
        try self.commandItem(a, .insert_line_after, true),
        .separator,
        try self.commandItem(a, .select_all, true),
    });
    const goto = try a.dupe(ContextMenu.Item, &.{
        try self.commandItem(a, .go_to_line, true),
        try self.commandItem(a, .go_to_matching_brace, true),
    });
    const items = try a.dupe(ContextMenu.Item, &.{
        try self.commandItem(a, .cut, has_selection),
        try self.commandItem(a, .copy, has_selection),
        try self.commandItem(a, .paste, self.clipboard.text.items.len > 0),
        .separator,
        .{ .submenu = .{ .label = "Advanced", .items = advanced } },
        .{ .submenu = .{ .label = "Goto", .items = goto } },
        .separator,
        try self.commandItem(a, .toggle_comment, true),
        .separator,
        try self.commandItem(a, .go_to_definition, self.currentServer() != null),
    });
    self.context_target = .editor;
    self.context_menu.show(items, x, y);
}

fn tabItem(tab_action: ContextMenu.TabAction, shortcut: []const u8) ContextMenu.Item {
    return menuAction(.{ .tab = tab_action }, tab_action.label(), shortcut, true);
}

/// EditorManager's tab context menus, with and without a file.
fn showTabMenu(self: *App, editor: *Editor, x: i32, y: i32) !void {
    const a = self.context_menu.begin();
    const close_key = try self.shortcutText(a, .close_file);
    var items: std.ArrayList(ContextMenu.Item) = .empty;
    try items.appendSlice(a, &.{
        tabItem(.close, close_key),
        tabItem(.close_others, ""),
        tabItem(.close_left, ""),
        tabItem(.close_right, ""),
        tabItem(.close_all, ""),
    });
    if (editor.path != null) {
        try items.appendSlice(a, &.{
            .separator,
            tabItem(.close_same_folder, ""),
            tabItem(.close_other_folders, ""),
            .separator,
            tabItem(.copy_path, ""),
        });
    }
    self.context_target = .{ .tab = editor };
    self.context_menu.show(items.items, x, y);
}

fn contextMenuResult(self: *App, result: ContextMenu.Result) !void {
    switch (result) {
        .none, .close => {},
        .run => |id| switch (id) {
            .command => |command| try self.runCommand(command),
            .file => |file_action| try self.runFileAction(file_action),
            .tab => |tab_action| switch (self.context_target) {
                .tab => |editor| try self.runTabAction(tab_action, editor),
                else => {},
            },
        },
    }
}

// ---------------------------------------------------------------------------
// The folder view's actions (BaseFolderView, MultiFolderView)
// ---------------------------------------------------------------------------

/// BaseFolderView::contextDir: the folder itself, or a file's folder.
fn contextDir(self: *App) []const u8 {
    const path = self.context_path.items;
    switch (self.context_target) {
        .tree => |t| if (t.kind == .directory) return path,
        else => {},
    }
    return std.fs.path.dirname(path) orelse ".";
}

/// `path` made absolute without resolving a link at its end
/// (QFileInfo::absoluteFilePath). Owned.
fn absolutePath(self: *App, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return self.allocator.dupe(u8, path);
    const dir = std.fs.path.dirname(path) orelse ".";
    const real_dir = try std.Io.Dir.cwd().realPathFileAlloc(self.io, dir, self.allocator);
    defer self.allocator.free(real_dir);
    const base = std.fs.path.basename(path);
    if (base.len == 0 or std.mem.eql(u8, base, ".")) return self.allocator.dupe(u8, real_dir);
    return std.fs.path.join(self.allocator, &.{ real_dir, base });
}

fn runFileAction(self: *App, file_action: ContextMenu.FileAction) !void {
    const path = self.context_path.items;
    switch (file_action) {
        .open_folder => try self.showOpenFolder(),
        .open_file => _ = try self.openFile(path),
        // The folder view's paths are absolute, as its dialogs show them.
        .new_file, .new_folder, .rename_file, .rename_folder => {
            const target = try self.absolutePath(if (file_action == .new_file or file_action == .new_folder) self.contextDir() else path);
            defer self.allocator.free(target);
            try self.input_dialog.show(switch (file_action) {
                .new_file => .new_file,
                .new_folder => .new_folder,
                .rename_file => .rename_file,
                else => .rename_folder,
            }, target);
        },
        .move_to_trash, .delete_file, .delete_folder => {
            const absolute = try self.absolutePath(path);
            defer self.allocator.free(absolute);
            self.prompt_path.clearRetainingCapacity();
            try self.prompt_path.appendSlice(self.allocator, absolute);
            self.prompt = .{ .confirm_file = file_action };
        },
        .copy => {
            // BaseFolderView::copyFile puts the item's URL on the clipboard.
            const absolute = try self.absolutePath(path);
            self.clearFileClipboard();
            self.file_clipboard.append(self.allocator, absolute) catch |err| {
                self.allocator.free(absolute);
                return err;
            };
        },
        .paste => try self.startPaste(self.contextDir()),
        .copy_path => {
            const absolute = try self.absolutePath(path);
            defer self.allocator.free(absolute);
            try self.clipboard.setText(absolute);
        },
        .reload_folder => self.refreshTree(),
        .close_folder => if (self.tree.rootIndex(path)) |index| try self.closeFolder(index),
    }
}

fn clearFileClipboard(self: *App) void {
    for (self.file_clipboard.items) |item| self.allocator.free(item);
    self.file_clipboard.clearRetainingCapacity();
}

/// A message box with OK (QMessageBox::information).
fn showMessage(self: *App, title: []const u8, text: []const u8) !void {
    self.prompt_text.clearRetainingCapacity();
    try self.prompt_text.appendSlice(self.allocator, text);
    self.prompt = .{ .message = title };
}

/// The Create and rename dialogs' buttons other than Cancel.
fn acceptInputDialog(self: *App, button: usize) !void {
    const dialog = &self.input_dialog;
    dialog.hide();
    const name = dialog.value();
    const target = dialog.target.items;
    switch (dialog.purpose) {
        // BaseFolderView::newFile.
        .new_file => {
            if (name.len == 0) return;
            const path = FileOps.createFile(self.allocator, self.io, target, name) catch |err| {
                return self.showMessage("Create File", if (err == error.AlreadyExists) "A file with that name already exists!" else "Failed to create the file!");
            };
            defer self.allocator.free(path);
            self.refreshTree();
            // Create and Edit.
            if (button == 1) _ = try self.openFile(path);
        },
        // BaseFolderView::newFolder.
        .new_folder => {
            if (name.len == 0) return;
            const path = FileOps.createFolder(self.allocator, self.io, target, name) catch |err| {
                return self.showMessage("Create Folder", if (err == error.AlreadyExists) "A folder with that name already exists!" else "Failed to create the folder!");
            };
            self.allocator.free(path);
            self.refreshTree();
        },
        // BaseFolderView::renameFile and renameFolder.
        .rename_file, .rename_folder => {
            if (name.len == 0 or std.mem.eql(u8, name, std.fs.path.basename(target))) return;
            const file = dialog.purpose == .rename_file;
            const path = FileOps.rename(self.allocator, self.io, target, name) catch {
                return self.showMessage(if (file) "Rename File" else "Rename Folder", if (file) "Failed to rename the file!" else "Failed to rename the folder!");
            };
            self.allocator.free(path);
            self.refreshTree();
        },
    }
}

/// The confirmed Delete File, Delete Folder and Move To Trash.
fn removeConfirmed(self: *App, file_action: ContextMenu.FileAction) !void {
    const path = self.prompt_path.items;
    switch (file_action) {
        .delete_file => std.Io.Dir.cwd().deleteFile(self.io, path) catch {
            return self.showMessage("Delete File", "Failed to delete the file!");
        },
        .delete_folder => std.Io.Dir.cwd().deleteTree(self.io, path) catch {
            return self.showMessage("Delete Folder", "Failed to delete the folder!");
        },
        .move_to_trash => {
            const trash = try FileOps.findTrash(self.allocator, self.io, self.data_home, if (self.home_dir.len > 0) self.home_dir else null) orelse {
                self.output.print(.err, "cannot move file to trash \"{s}\"", .{path});
                return;
            };
            defer trash.deinit(self.allocator);
            const time = try FileOps.localTimeString(self.allocator, self.io, self.tz_env, std.Io.Timestamp.now(self.io, .real).toSeconds());
            defer self.allocator.free(time);
            FileOps.moveToTrash(self.allocator, self.io, trash, path, time) catch {
                self.output.print(.err, "cannot move file to trash \"{s}\"", .{path});
            };
        },
        else => {},
    }
    self.refreshTree();
}

/// BaseFolderView::pasteFile into `dir`.
fn startPaste(self: *App, dir: []const u8) !void {
    if (self.file_clipboard.items.len == 0) return;
    const sources = try self.allocator.alloc([]u8, self.file_clipboard.items.len);
    var made: usize = 0;
    errdefer {
        for (sources[0..made]) |source| self.allocator.free(source);
        self.allocator.free(sources);
    }
    for (self.file_clipboard.items, sources) |item, *source| {
        source.* = try self.allocator.dupe(u8, item);
        made += 1;
    }
    const dir_copy = try self.allocator.dupe(u8, dir);
    if (self.paste) |old| old.deinit(self.allocator);
    self.paste = .{ .sources = sources, .dir = dir_copy };
    try self.continuePaste(null);
}

fn finishPaste(self: *App) void {
    if (self.paste) |paste| paste.deinit(self.allocator);
    self.paste = null;
    self.refreshTree();
}

fn reportPasteFailure(self: *App, source: []const u8, _: []const u8) void {
    self.output.print(.err, "cannot paste file {s}", .{source});
}

/// Copies the remaining paths; stops at a name that is taken to ask,
/// unless an "All" answer was given. `answer` is the answer for the path
/// at `next`.
fn continuePaste(self: *App, answer: ?PasteAnswer) !void {
    const paste = &(self.paste orelse return);
    const dst_path = std.Io.Dir.cwd().realPathFileAlloc(self.io, paste.dir, self.allocator) catch |err| {
        self.output.print(.err, "Paste: {s}: {s}", .{ paste.dir, @errorName(err) });
        return self.finishPaste();
    };
    defer self.allocator.free(dst_path);
    var given = answer;
    while (paste.next < paste.sources.len) : (paste.next += 1) {
        const source = paste.sources[paste.next];
        if (!FileOps.exists(self.io, source)) continue;
        const real = std.Io.Dir.cwd().realPathFileAlloc(self.io, source, self.allocator) catch continue;
        defer self.allocator.free(real);
        const name = std.fs.path.basename(source);
        const source_parent = std.fs.path.dirname(real) orelse real;
        const is_dir = blk: {
            const stat = std.Io.Dir.cwd().statFile(self.io, source, .{}) catch break :blk false;
            break :blk stat.kind == .directory;
        };
        const same_folder = std.mem.eql(u8, source_parent, dst_path);
        if (is_dir and !same_folder) {
            if (std.mem.eql(u8, real, dst_path) or isInside(dst_path, real)) {
                self.output.print(.err, "You can't paste \"{s}\" at this location because you can't paste an item into itself.", .{real});
                continue;
            }
            const existing = try std.fs.path.join(self.allocator, &.{ dst_path, name });
            defer self.allocator.free(existing);
            if (FileOps.exists(self.io, existing) and isInside(real, existing)) {
                self.output.print(.err, "The folder \"{s}\" can't be replaced by an item it contains.", .{real});
                continue;
            }
        }
        var dst_name: []u8 = if (same_folder)
            try FileOps.copyName(self.allocator, self.io, dst_path, name)
        else
            try self.allocator.dupe(u8, name);
        defer self.allocator.free(dst_name);
        const taken_path = try std.fs.path.join(self.allocator, &.{ dst_path, dst_name });
        defer self.allocator.free(taken_path);
        if (FileOps.exists(self.io, taken_path)) {
            const choice = paste.all orelse given orelse {
                self.prompt_text.clearRetainingCapacity();
                try self.prompt_text.appendSlice(self.allocator, dst_name);
                self.prompt = .paste_conflict;
                return;
            };
            switch (choice) {
                .keep_both => {
                    const both = try FileOps.keepBothName(self.allocator, self.io, dst_path, name);
                    self.allocator.free(dst_name);
                    dst_name = both;
                },
                .replace => self.trashForPaste(taken_path),
            }
        }
        given = null;
        if (is_dir) {
            FileOps.copyTree(self.allocator, self.io, source, dst_path, dst_name, self, reportPasteFailure) catch {
                self.output.print(.err, "copy dir {s} false!", .{source});
            };
        } else {
            const dest = try std.fs.path.join(self.allocator, &.{ dst_path, dst_name });
            defer self.allocator.free(dest);
            FileOps.copyFile(self.io, source, dest) catch self.reportPasteFailure(source, dst_path);
        }
    }
    self.finishPaste();
}

/// Replace: FileUtil::moveToTrash on the item in the way.
fn trashForPaste(self: *App, path: []const u8) void {
    const trash = (FileOps.findTrash(self.allocator, self.io, self.data_home, if (self.home_dir.len > 0) self.home_dir else null) catch null) orelse {
        self.output.print(.err, "cannot move file to trash \"{s}\"", .{path});
        return;
    };
    defer trash.deinit(self.allocator);
    const time = FileOps.localTimeString(self.allocator, self.io, self.tz_env, std.Io.Timestamp.now(self.io, .real).toSeconds()) catch return;
    defer self.allocator.free(time);
    FileOps.moveToTrash(self.allocator, self.io, trash, path, time) catch {
        self.output.print(.err, "cannot move file to trash \"{s}\"", .{path});
    };
}

/// Whether `path` lies below the folder `dir`.
fn isInside(path: []const u8, dir: []const u8) bool {
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

fn answerPasteConflict(self: *App, key: Key) !void {
    const Choice = enum { stop, keep_both, keep_both_all, replace, replace_all };
    const choice: Choice = if (key.matchesAny(&.{ 's', Key.escape, Key.enter, Key.kp_enter }, .{}))
        .stop
    else if (key.matches('b', .{}))
        .keep_both
    else if (key.matches('a', .{}))
        .keep_both_all
    else if (key.matches('r', .{}))
        .replace
    else if (key.matches('l', .{}))
        .replace_all
    else
        return;
    self.prompt = null;
    switch (choice) {
        .stop => self.finishPaste(),
        .keep_both => try self.continuePaste(.keep_both),
        .replace => try self.continuePaste(.replace),
        .keep_both_all => {
            if (self.paste) |*paste| paste.all = .keep_both;
            try self.continuePaste(null);
        },
        .replace_all => {
            if (self.paste) |*paste| paste.all = .replace;
            try self.continuePaste(null);
        },
    }
}

// ---------------------------------------------------------------------------
// The tab menu's actions (EditorManager)
// ---------------------------------------------------------------------------

fn runTabAction(self: *App, tab_action: ContextMenu.TabAction, editor: *Editor) !void {
    const index = std.mem.indexOfScalar(*Editor, self.editors.items, editor) orelse return;
    var list: std.ArrayList(*Editor) = .empty;
    defer list.deinit(self.allocator);
    switch (tab_action) {
        .close => return self.closeEditor(index),
        .close_all => {
            self.close_all_remaining = self.editors.items.len;
            return self.continueCloseAll();
        },
        .copy_path => {
            const path = editor.path orelse return;
            const absolute = try self.absolutePath(path);
            defer self.allocator.free(absolute);
            return self.clipboard.setText(absolute);
        },
        .close_others => for (self.editors.items, 0..) |other, i| {
            if (i != index) try list.append(self.allocator, other);
        },
        .close_left => try list.appendSlice(self.allocator, self.editors.items[0..index]),
        .close_right => try list.appendSlice(self.allocator, self.editors.items[index + 1 ..]),
        .close_same_folder, .close_other_folders => {
            const path = editor.path orelse return;
            const dir = std.fs.path.dirname(path) orelse ".";
            const same = tab_action == .close_same_folder;
            if (same) try list.append(self.allocator, editor);
            for (self.editors.items, 0..) |other, i| {
                if (i == index) continue;
                const other_path = other.path orelse continue;
                const other_dir = std.fs.path.dirname(other_path) orelse ".";
                if (try self.samePath(dir, other_dir) == same) try list.append(self.allocator, other);
            }
        },
    }
    try self.close_queue.appendSlice(self.allocator, list.items);
    try self.continueCloseQueue();
}

/// Closes the queued tabs in turn; one with unsaved changes asks first,
/// and Cancel skips it.
fn continueCloseQueue(self: *App) !void {
    while (self.close_queue.items.len > 0) {
        const editor = self.close_queue.items[0];
        const index = std.mem.indexOfScalar(*Editor, self.editors.items, editor) orelse {
            _ = self.close_queue.orderedRemove(0);
            continue;
        };
        if (editor.modified) {
            self.setCurrent(index);
            self.focus = .editor;
            self.prompt = .{ .save_changes = .{ .editor = editor, .reason = .close_queue } };
            return;
        }
        _ = self.close_queue.orderedRemove(0);
        try self.removeEditor(index);
    }
}

// ---------------------------------------------------------------------------
// Backups
// ---------------------------------------------------------------------------

/// The folder a backup is of: the open folder holding the current file,
/// else the folder selected in the folder view. A real path, owned.
fn backupRoot(self: *App) !?[:0]u8 {
    const cwd = std.Io.Dir.cwd();
    if (self.editor.path) |path| {
        const file = cwd.realPathFileAlloc(self.io, path, self.allocator) catch null;
        defer if (file) |f| self.allocator.free(f);
        if (file) |real_file| {
            var best: ?[:0]u8 = null;
            for (self.tree.roots.items) |root| {
                const real_root = cwd.realPathFileAlloc(self.io, root.path, self.allocator) catch continue;
                const inside = std.mem.startsWith(u8, real_file, real_root) and real_file.len > real_root.len and
                    (real_file[real_root.len] == '/' or std.mem.eql(u8, real_root, "/"));
                if (inside and (best == null or real_root.len > best.?.len)) {
                    if (best) |old| self.allocator.free(old);
                    best = real_root;
                } else {
                    self.allocator.free(real_root);
                }
            }
            if (best) |root| return root;
        }
    }
    const index = self.tree.selectedFolder() orelse return null;
    return try cwd.realPathFileAlloc(self.io, self.tree.roots.items[index].path, self.allocator);
}

/// Backup > Backup Options: opens the folder's `.backupignore`, writing
/// the suggested patterns to it first when there is none.
fn showBackupOptions(self: *App) !void {
    const root = try self.backupRoot() orelse {
        return self.showMessage("Backup Options", "Open a folder to back it up.");
    };
    defer self.allocator.free(root);
    const path = try std.fs.path.join(self.allocator, &.{ root, Backup.config_name });
    defer self.allocator.free(path);
    const cwd = std.Io.Dir.cwd();
    if (cwd.statFile(self.io, path, .{})) |_| {} else |err| switch (err) {
        error.FileNotFound => {
            const text = try Backup.suggest(self.allocator, self.io, root);
            defer self.allocator.free(text);
            const file = try cwd.createFile(self.io, path, .{ .exclusive = true });
            defer file.close(self.io);
            try file.writeStreamingAll(self.io, text);
            self.output.print(.info, "Wrote {s} with the suggested patterns; edit and save it to change them.", .{path});
            self.refreshTree();
        },
        else => return err,
    }
    _ = try self.openFile(path);
}

/// Backup > Take Backup: the folder, less what its `.backupignore` (or the
/// suggestions) leave out, to `~/backups/<date>_<hh-mm>/<folder>.tar.gz`
/// in the background.
fn takeBackup(self: *App) !void {
    self.bottom = .output;
    if (self.backup.running()) {
        self.output.print(.err, "A backup is being taken; wait for it to finish.", .{});
        return;
    }
    const root = try self.backupRoot() orelse {
        return self.showMessage("Take Backup", "Open a folder to back it up.");
    };
    defer self.allocator.free(root);
    if (self.home_dir.len == 0) {
        self.output.print(.err, "Backup: the home folder is not known (HOME is not set).", .{});
        return;
    }
    var from_file = false;
    var patterns = try Backup.loadPatterns(self.allocator, self.io, root, &from_file);
    errdefer patterns.deinit(self.allocator);
    const backups = try std.fs.path.join(self.allocator, &.{ self.home_dir, "backups" });
    defer self.allocator.free(backups);
    const time = try FileOps.localTimeString(self.allocator, self.io, self.tz_env, std.Io.Timestamp.now(self.io, .real).toSeconds());
    defer self.allocator.free(time);
    const dest = Backup.destination(self.allocator, self.io, backups, time, std.fs.path.basename(root)) catch |err| {
        self.output.print(.err, "Backup: cannot make a folder in {s}: {s}", .{ backups, @errorName(err) });
        patterns.deinit(self.allocator);
        return;
    };
    // The backups themselves, when they are inside the folder.
    const backups_real = std.Io.Dir.cwd().realPathFileAlloc(self.io, backups, self.allocator) catch null;
    defer if (backups_real) |path| self.allocator.free(path);
    if (from_file) {
        self.output.print(.info, "Backing up {s} to {s}, leaving out what {s} lists...", .{ root, dest, Backup.config_name });
    } else {
        self.output.print(.info, "Backing up {s} to {s}; there is no {s}, so the suggested files are left out (Backup > Backup Options shows them)...", .{ root, dest, Backup.config_name });
    }
    self.backup.start(root, patterns, backups_real, dest) catch |err| {
        self.output.print(.err, "Backup could not start: {s}", .{@errorName(err)});
        return;
    };
}

fn pollBackup(self: *App) void {
    const result = self.backup.poll() orelse return;
    defer result.deinit(self.allocator);
    for (result.problems) |problem| {
        self.output.print(.warning, "Not backed up: {s}: {s}", .{ problem.path, problem.reason });
    }
    if (result.err) |err| {
        self.output.print(.err, "Backup failed: {s}", .{@errorName(err)});
        return;
    }
    const stats = result.stats;
    self.output.print(.info, "Backup written: {s} ({d} files, {d} folders, {d} links; {d} left out; {Bi:.1} from {Bi:.1})", .{
        result.dest, stats.files, stats.folders, stats.links, stats.left_out, stats.archive_bytes, stats.bytes,
    });
}

// ---------------------------------------------------------------------------
// Menus
// ---------------------------------------------------------------------------

fn findAction(self: *App, find_action: FindPanel.Action) !void {
    switch (find_action) {
        .none => {},
        .find_next => try self.findNext(false),
        .replace => try self.replace(false),
        .replace_all => try self.replace(true),
        .close => self.hideFind(),
    }
}

fn searchAction(self: *App, search_action: SearchPanel.Action) !void {
    switch (search_action) {
        .none => {},
        .start => try self.startFileSearch(),
        .cancel => self.cancelFileSearch(),
        .current_folder => try self.searchCurrentFolder(),
        .open => |index| try self.openSearchResult(index),
    }
}

fn panelUsesAltKey(self: *App, key: Key) bool {
    if (key.codepoint > 0x7f) return false;
    const letter = std.ascii.toLower(@intCast(key.codepoint));
    return switch (self.focus) {
        .find => std.mem.indexOfScalar(u8, FindPanel.alt_keys, letter) != null,
        .output => self.bottom == .search and std.mem.indexOfScalar(u8, SearchPanel.alt_keys, letter) != null,
        else => false,
    };
}

/// Which items are disabled and checked, as LiteIDE updates its actions.
fn updateMenuState(self: *App) void {
    var disabled: std.EnumSet(MenuBar.Command) = .empty;
    var checked: std.EnumSet(MenuBar.Command) = .empty;
    if (!self.editor.undo.canUndo()) disabled.insert(.undo);
    if (!self.editor.undo.canRedo()) disabled.insert(.redo);
    // EditorManager::updateNavigatorActions.
    if (self.history_position == 0) disabled.insert(.navigate_backward);
    if (self.history_position + 1 >= self.history.items.len) disabled.insert(.navigate_forward);
    if (self.tree.roots.items.len == 0) {
        disabled.insert(.close_folder);
        disabled.insert(.close_all_folders);
    }
    // LiteBuild has no build for an editor without a file.
    if (self.editor.path == null) {
        disabled.insert(.build_configuration);
        disabled.insert(.build);
        disabled.insert(.build_and_run);
        disabled.insert(.@"test");
    }
    if (!self.runner.running) disabled.insert(.stop_action);
    // The current file's project's mode.
    if (self.editorDir()) |folder| {
        self.selectBuildProject(folder) catch {};
        checked.insert(switch (self.build_optimize) {
            .debug => .optimize_debug,
            .safe => .optimize_release_safe,
            .fast => .optimize_release_fast,
            .small => .optimize_release_small,
        });
    } else {
        disabled.insert(.optimize_debug);
        disabled.insert(.optimize_release_safe);
        disabled.insert(.optimize_release_fast);
        disabled.insert(.optimize_release_small);
    }
    if (!self.tree_visible) checked.insert(.hide_sidebar);
    checked.insert(if (self.bottom == .output) .build_output else .search_result);
    self.menu_bar.disabled = disabled;
    self.menu_bar.checked = checked;
}

/// Runs a menu item; editing items act on the editor as their keys do.
fn runCommand(self: *App, command: MenuBar.Command) !void {
    if (command.scope() == .editor and command != .code_complete) {
        self.focus = .editor;
        const version = self.editor.version;
        try self.editor.runCommand(command);
        return self.signatureAfterChange(version);
    }
    switch (command) {
        .new_file => try self.showNewFile(),
        .open_file => try self.showOpenFile(),
        .open_folder => try self.showOpenFolder(),
        .save => try self.save(),
        .save_as => try self.showSaveAs(self.editor, .none),
        .save_all => {
            self.save_all_next = 0;
            try self.continueSaveAll();
        },
        .close_file => try self.closeEditor(self.current),
        .close_all_files => {
            self.close_all_remaining = self.editors.items.len;
            try self.continueCloseAll();
        },
        .close_folder => if (self.tree.selectedFolder()) |index| try self.closeFolder(index),
        .close_all_folders => self.closeAllFolders(),
        .exit => self.requestQuit(),

        .go_to_line => try self.showQuickOpen(.lines),
        .code_complete => {
            self.focus = .editor;
            try self.completeAtCursor(true);
        },

        .find => try self.showFind(false),
        .find_next => try self.findNext(false),
        .find_previous => try self.findNext(true),
        .replace => try self.showFind(true),
        .file_search => try self.showFileSearch(),

        .hide_sidebar => self.toggleSideBar(),
        .build_output => self.showBottom(.output),
        .search_result => self.showBottom(.search),
        .navigate_backward => try self.goBack(),
        .navigate_forward => try self.goForward(),
        .next_tab => self.switchTab(true),
        .previous_tab => self.switchTab(false),
        .next_panel => self.focus = self.nextFocus(),
        .options => try self.showOptions(),
        .next_error => try self.jumpToProblem(true),
        .previous_error => try self.jumpToProblem(false),

        .quick_open_file => try self.showQuickOpen(.files),
        .quick_open_symbol => try self.showQuickOpen(.symbols),
        .go_to_definition => try self.goToDefinition(),

        .build_configuration => try self.showBuildMenu(),
        .optimize_debug, .optimize_release_safe, .optimize_release_fast, .optimize_release_small => {
            const folder = self.editorDir() orelse return;
            try self.selectBuildProject(folder);
            self.build_optimize = command.optimizeMode().?;
        },
        .stop_action => try self.stopBuild(),
        .clear_output => self.output.clear(),
        .build => try self.startBuild(.build),
        .build_and_run => try self.startBuild(.run),
        .@"test" => try self.startBuild(.@"test"),

        .backup_options => try self.showBackupOptions(),
        .take_backup => try self.takeBackup(),
        .about => self.prompt = .about,
        .undo,
        .redo,
        .cut,
        .copy,
        .paste,
        .select_all,
        .duplicate,
        .copy_line,
        .delete_line,
        .cut_line,
        .move_line_up,
        .move_line_down,
        .copy_line_up,
        .copy_line_down,
        .join_lines,
        .insert_line_before,
        .insert_line_after,
        .go_to_matching_brace,
        .toggle_comment,
        => unreachable,
    }
}

fn showOptions(self: *App) !void {
    const ids = try ColorScheme.listIds(self.allocator, self.io, self.themes_dir);
    const truecolor = std.mem.eql(u8, self.base_theme.name, theme_module.truecolor.name);
    self.options_dialog.setSchemes(ids, if (truecolor) null else "This terminal has no 24-bit color, so its own palette is used.");
    self.options_dialog.show(.{
        .editor = self.editor_options,
        .general = self.general_options,
        .output = self.output_options,
        .language_servers = self.language_server_options,
        .color_scheme = self.color_scheme,
        .keymap = self.keymap,
    });
}

fn setCompletionOptions(self: *App) void {
    self.completion.fuzzy = self.editor_options.completion_fuzzy;
    self.completion.case_sensitive = self.editor_options.completion_case_sensitive;
}

/// OK and Apply in View > Options; the settings are saved at once.
fn applyOptions(self: *App, values: OptionsDialog.Values) void {
    self.editor_options = values.editor;
    self.general_options = values.general;
    self.output_options = values.output;
    self.language_server_options = values.language_servers;
    if (!std.mem.eql(u8, values.color_scheme, self.color_scheme)) {
        self.setColorScheme(values.color_scheme) catch {};
        self.applyColorScheme();
    }
    // LiteIDE clears the marks when they are turned off.
    if (!self.language_server_options.show_diagnostics) {
        for (self.editors.items) |editor| editor.clearDiagnostics();
    }
    self.keymap = values.keymap;
    self.saveSettings() catch |err| {
        self.output.print(.err, "Saving the settings to {s} failed: {s}", .{ self.settings_path orelse "", @errorName(err) });
    };
}

// ---------------------------------------------------------------------------
// Color schemes
// ---------------------------------------------------------------------------

fn setColorScheme(self: *App, id: []const u8) !void {
    if (std.mem.eql(u8, id, self.color_scheme)) return;
    const copy = try self.allocator.dupe(u8, id);
    self.allocator.free(self.color_scheme);
    self.color_scheme = copy;
}

/// The palette for the terminal's colors; main.zig sets it once the
/// terminal has answered.
pub fn setBaseTheme(self: *App, theme: Theme) void {
    self.base_theme = theme;
    self.theme = theme;
    self.applyColorScheme();
}

/// EditorManager::loadColorStyleScheme: the scheme's colors go on the
/// 24-bit palette; a scheme that cannot be read is reported and the
/// colors stay as they were.
fn applyColorScheme(self: *App) void {
    _ = self.loadColorScheme();
}

/// False if the scheme could not be read.
fn loadColorScheme(self: *App) bool {
    if (!std.mem.eql(u8, self.base_theme.name, theme_module.truecolor.name)) {
        self.theme = self.base_theme;
        return true;
    }
    const parsed = ColorScheme.load(self.allocator, self.io, self.themes_dir, self.color_scheme) catch |err| {
        self.output.print(.err, "Color scheme \"{s}\": {s}", .{ self.color_scheme, @errorName(err) });
        return false;
    };
    defer parsed.deinit();
    self.theme = ColorScheme.apply(self.base_theme, parsed.value);
    return true;
}

/// Options > Color Style > Edit: the scheme's file opens in the editor
/// (LiteEditorOption::editStyleFile); a built-in scheme is copied first.
fn editColorScheme(self: *App, id: []const u8) !void {
    const dir = self.themes_dir orelse {
        self.output.print(.err, "No folder for color schemes: neither XDG_CONFIG_HOME nor HOME is set.", .{});
        return;
    };
    const path = ColorScheme.editablePath(self.allocator, self.io, dir, id) catch |err| {
        self.output.print(.err, "Copying the color scheme \"{s}\" to {s} failed: {s}", .{ id, dir, @errorName(err) });
        return;
    };
    defer self.allocator.free(path);
    _ = try self.openFile(path);
}

/// After a save: the file of the color scheme in use applies at once.
fn checkSchemeSaves(self: *App) !void {
    for (self.editors.items) |editor| {
        if (editor.saves == editor.scheme_saves_seen) continue;
        editor.scheme_saves_seen = editor.saves;
        const dir = self.themes_dir orelse continue;
        const path = editor.path orelse continue;
        const scheme_path = try ColorScheme.userPath(self.allocator, dir, self.color_scheme);
        defer self.allocator.free(scheme_path);
        if (!try self.samePath(path, scheme_path)) continue;
        if (self.loadColorScheme()) self.output.print(.info, "Applied the color scheme \"{s}\".", .{self.color_scheme});
    }
}

// ---------------------------------------------------------------------------
// Settings
// ---------------------------------------------------------------------------

/// Reads the settings file, if there is one; problems are reported and
/// the defaults kept.
pub fn loadSettings(self: *App, xdg_config_home: ?[]const u8, home: ?[]const u8) !void {
    self.settings_path = try Settings.path(self.allocator, xdg_config_home, home);
    try self.setColorScheme(ColorScheme.default_id);
    const path = self.settings_path orelse return;
    if (std.fs.path.dirname(path)) |dir| self.themes_dir = try std.fs.path.join(self.allocator, &.{ dir, "themes" });
    const parsed = Settings.load(self.allocator, self.io, path) catch |err| {
        self.output.print(.err, "Reading the settings from {s} failed: {s}; using the defaults.", .{ path, @errorName(err) });
        return;
    } orelse return;
    defer parsed.deinit();
    const stored = parsed.value;
    self.editor_options = stored.editor;
    self.general_options = stored.general;
    self.output_options = stored.output;
    self.language_server_options = stored.language_servers;
    try self.setColorScheme(stored.color_scheme);
    self.find.match_word = stored.find.match_word;
    self.find.match_case = stored.find.match_case;
    self.find.regex = stored.find.regex;
    self.find.wrap_around = stored.find.wrap_around;
    self.search_panel.match_word = stored.file_search.match_word;
    self.search_panel.match_case = stored.file_search.match_case;
    self.search_panel.regex = stored.file_search.regex;
    self.search_panel.sub_dirs = stored.file_search.sub_dirs;
    self.search_panel.auto_switch = stored.file_search.auto_switch;
    for (stored.build) |args| {
        const folder = try self.allocator.dupe(u8, args.folder);
        errdefer self.allocator.free(folder);
        const build_args = try self.allocator.dupe(u8, args.build_args);
        errdefer self.allocator.free(build_args);
        const run_args = try self.allocator.dupe(u8, args.run_args);
        errdefer self.allocator.free(run_args);
        try self.project_args.append(self.allocator, .{ .folder = folder, .build_args = build_args, .run_args = run_args, .optimize = args.optimize });
    }
    var invalid: std.ArrayList(u8) = .empty;
    defer invalid.deinit(self.allocator);
    try Settings.applyKeys(&self.keymap, stored.keys, &invalid, self.allocator);
    if (invalid.items.len > 0) self.output.print(.warning, "Unreadable keys for {s}; their default keys are used.", .{invalid.items});
}

/// Writes everything View > Options sets and what zedit remembers.
pub fn saveSettings(self: *App) !void {
    const path = self.settings_path orelse return;
    try self.storeBuildArgs();
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const build = try arena.alloc(Settings.BuildArgs, self.project_args.items.len);
    for (self.project_args.items, build) |args, *out| {
        out.* = .{ .folder = args.folder, .build_args = args.build_args, .run_args = args.run_args, .optimize = args.optimize };
    }
    try Settings.save(self.allocator, self.io, path, .{
        .editor = self.editor_options,
        .general = self.general_options,
        .output = self.output_options,
        .language_servers = self.language_server_options,
        .color_scheme = self.color_scheme,
        .find = .{
            .match_word = self.find.match_word,
            .match_case = self.find.match_case,
            .regex = self.find.regex,
            .wrap_around = self.find.wrap_around,
        },
        .file_search = .{
            .match_word = self.search_panel.match_word,
            .match_case = self.search_panel.match_case,
            .regex = self.search_panel.regex,
            .sub_dirs = self.search_panel.sub_dirs,
            .auto_switch = self.search_panel.auto_switch,
        },
        .build = build,
        .keys = try Settings.changedKeys(arena, &self.keymap),
    });
}

/// The project a folder belongs to: the nearest folder upward with a
/// `build.zig`, as `zig build` finds it, else the folder itself. Owned.
fn projectOf(self: *App, folder: []const u8) ![]u8 {
    const real = try std.Io.Dir.cwd().realPathFileAlloc(self.io, folder, self.allocator);
    defer self.allocator.free(real);
    var dir: []const u8 = real;
    while (true) {
        const build_file = try std.fs.path.join(self.allocator, &.{ dir, "build.zig" });
        defer self.allocator.free(build_file);
        if (std.Io.Dir.cwd().statFile(self.io, build_file, .{})) |_| {
            return self.allocator.dupe(u8, dir);
        } else |_| {}
        dir = std.fs.path.dirname(dir) orelse break;
    }
    return self.allocator.dupe(u8, real);
}

/// Gives the build popup the arguments of the project `folder` belongs
/// to, keeping the previous project's.
fn selectBuildProject(self: *App, folder: []const u8) !void {
    const project = try self.projectOf(folder);
    if (self.build_project) |current| if (std.mem.eql(u8, current, project)) {
        self.allocator.free(project);
        return;
    };
    try self.storeBuildArgs();
    if (self.build_project) |old| self.allocator.free(old);
    self.build_project = project;
    var build_args: []const u8 = "";
    var run_args: []const u8 = "";
    self.build_optimize = .debug;
    for (self.project_args.items) |args| {
        if (std.mem.eql(u8, args.folder, project)) {
            build_args = args.build_args;
            run_args = args.run_args;
            self.build_optimize = args.optimize;
        }
    }
    _ = try self.build_menu.build_args.setText(build_args);
    _ = try self.build_menu.run_args.setText(run_args);
}

/// Keeps the popup's arguments under the current project.
fn storeBuildArgs(self: *App) !void {
    const project = self.build_project orelse return;
    const build_args = self.build_menu.build_args.value();
    const run_args = self.build_menu.run_args.value();
    for (self.project_args.items) |*args| {
        if (!std.mem.eql(u8, args.folder, project)) continue;
        const new_build = try self.allocator.dupe(u8, build_args);
        errdefer self.allocator.free(new_build);
        const new_run = try self.allocator.dupe(u8, run_args);
        self.allocator.free(args.build_args);
        self.allocator.free(args.run_args);
        args.build_args = new_build;
        args.run_args = new_run;
        args.optimize = self.build_optimize;
        return;
    }
    if (build_args.len == 0 and run_args.len == 0 and self.build_optimize == .debug) return;
    const folder = try self.allocator.dupe(u8, project);
    errdefer self.allocator.free(folder);
    const new_build = try self.allocator.dupe(u8, build_args);
    errdefer self.allocator.free(new_build);
    const new_run = try self.allocator.dupe(u8, run_args);
    errdefer self.allocator.free(new_run);
    try self.project_args.append(self.allocator, .{ .folder = folder, .build_args = new_build, .run_args = new_run, .optimize = self.build_optimize });
}

/// View > Hide SideBar.
fn toggleSideBar(self: *App) void {
    self.tree_visible = !self.tree_visible;
    if (!self.tree_visible and self.focus == .tree) self.focus = .editor;
}

/// EditorManager::closeAllEditors: closes the tabs from the first, asking
/// about unsaved changes; Cancel stops.
fn continueCloseAll(self: *App) !void {
    while (self.close_all_remaining > 0) {
        const editor = self.editors.items[0];
        if (editor.modified) {
            self.setCurrent(0);
            self.focus = .editor;
            self.prompt = .{ .save_changes = .{ .editor = editor, .reason = .close_all } };
            return;
        }
        self.close_all_remaining -= 1;
        try self.removeEditor(0);
    }
}

/// EditorManager::saveAllEditors; an untitled file is asked a name for.
fn continueSaveAll(self: *App) !void {
    while (self.save_all_next < self.editors.items.len) : (self.save_all_next += 1) {
        const editor = self.editors.items[self.save_all_next];
        if (!editor.modified) continue;
        if (editor.path == null) {
            self.setCurrent(self.save_all_next);
            self.focus = .editor;
            return self.showSaveAs(editor, .save_all);
        }
        editor.save(self.io) catch |err| {
            self.output.print(.err, "Saving {s} failed: {s}", .{ editor.displayName(), @errorName(err) });
            continue;
        };
        self.output.print(.success, "Saved {s}", .{editor.displayName()});
    }
}

fn quickOpenAction(self: *App, action: QuickOpen.Action) !void {
    switch (action) {
        .none => {},
        .close => self.quick_open.hide(),
        // QuickOpenFiles::selected: the popup stays if the file cannot
        // be opened.
        .open_file => |path| {
            const copy = try self.allocator.dupe(u8, path);
            defer self.allocator.free(copy);
            if (try self.openFile(copy)) self.quick_open.hide();
        },
        .go_to_line => |line| {
            self.quick_open.hide();
            // QuickOpenLines::selected
            if (line - 1 != self.editor.row) self.addHistory(self.editor, null);
            // LiteEditorWidgetBase::gotoLine(line - 1, 0, center).
            try self.editor.goTo(line - 1, 0);
            self.focus = .editor;
        },
        // GolangSymbol::gotoIndex: LiteApi::gotoLine without history.
        .preview_symbol => |position| try self.goToServerPosition(position),
        .go_to_symbol => |position| {
            self.quick_open.hide();
            try self.goToServerPosition(position);
            self.focus = .editor;
        },
    }
    if (self.quick_open.visible and self.quick_open.symbolsRequested()) try self.requestSymbols();
}

/// Puts the cursor of the current editor at a position the server gave,
/// centered (gotoLine with forceCenter).
fn goToServerPosition(self: *App, position: LspClient.Position) !void {
    const utf16 = if (self.currentServer()) |client| client.encoding == .utf16 else true;
    const row = @min(position.line, self.editor.lineCount() - 1);
    const offset = try self.editor.offsetOfPosition(row, position.character, utf16);
    const line_start = try self.editor.offsetOfPosition(row, 0, false);
    try self.editor.goTo(row, offset - line_start);
}

/// GolangSymbol::updateModel: the outline of the current file.
fn requestSymbols(self: *App) !void {
    const client = self.currentServer() orelse return self.quick_open.symbolsUnavailable();
    try self.syncDocument(self.editor);
    self.lsp_generation += 1;
    try client.request("textDocument/documentSymbol", .{
        .textDocument = DocumentId{ .uri = self.editor.lsp.uri.? },
    }, .{ .document_symbol = self.lsp_generation });
    self.symbols_request = .{ .generation = self.lsp_generation, .editor = self.editor };
}

fn showQuickOpen(self: *App, filter: QuickOpen.Filter) !void {
    var open_paths: std.ArrayList([]const u8) = .empty;
    defer open_paths.deinit(self.allocator);
    for (self.editors.items) |editor| {
        if (editor.path) |path| try open_paths.append(self.allocator, path);
    }
    // QuickOpenFiles::startFindThread: the open file's folder, then the
    // project folders.
    var folders: std.ArrayList([]const u8) = .empty;
    defer folders.deinit(self.allocator);
    if (self.editorDir()) |dir| try folders.append(self.allocator, dir);
    try self.tree.folderPaths(&folders);
    try self.quick_open.show(filter, .{
        .line_count = self.editor.lineCount(),
        .open_paths = open_paths.items,
        .folders = folders.items,
    });
    if (self.quick_open.symbolsRequested()) try self.requestSymbols();
}

fn showBottom(self: *App, bottom: Bottom) void {
    self.bottom = bottom;
    self.focus = .output;
}

/// The directory of the open file, as QFileInfo::path gives it.
fn editorDir(self: *App) ?[]const u8 {
    const path = self.editor.path orelse return null;
    return std.fs.path.dirname(path) orelse ".";
}

/// FileSearchManager::newSearch with the file system search.
fn showFileSearch(self: *App) !void {
    var selection: std.ArrayList(u8) = .empty;
    defer selection.deinit(self.allocator);
    if (self.editor.selection() != null) try self.editor.findSeed(&selection);
    try self.search_panel.showForm(selection.items, self.editorDir(), self.home_dir);
    self.showBottom(.search);
}

/// FileSearch::currentDir.
fn searchCurrentFolder(self: *App) !void {
    if (self.editorDir()) |dir| try self.search_panel.setDirectory(dir);
}

/// FileSearch::findInFiles.
fn startFileSearch(self: *App) !void {
    const options = self.search_panel.options();
    if (options.text.len == 0 or options.path.len == 0) return;
    // saveAllEditors
    for (self.editors.items) |editor| {
        if (!editor.modified or editor.path == null) continue;
        try editor.save(self.io);
        self.output.print(.success, "Saved {s}", .{editor.displayName()});
    }
    var diagnostic: Regex.Diagnostic = .{};
    self.file_search.start(options, &diagnostic) catch |err| switch (err) {
        error.InvalidPattern => return self.search_panel.searchFailed(diagnostic.message),
        else => return err,
    };
    try self.search_panel.searchStarted();
}

fn cancelFileSearch(self: *App) void {
    if (!self.file_search.running) return;
    self.file_search.canceled.store(true, .release);
}

fn pollFileSearch(self: *App) !void {
    if (!self.file_search.running) return;
    const canceled = self.file_search.canceled.load(.acquire);
    const progress = try self.file_search.poll(&self.search_files, &self.search_matches) orelse return;
    defer {
        self.search_files.clearRetainingCapacity();
        self.search_matches.clearRetainingCapacity();
    }
    self.search_panel.addResults(self.search_files.items, self.search_matches.items) catch |err| {
        for (self.search_files.items) |path| self.allocator.free(path);
        for (self.search_matches.items) |match| self.allocator.free(match.text);
        return err;
    };
    if (progress.finished) self.search_panel.searchFinished(progress, canceled);
}

/// FileSearchManager::activated: the result's line, centered, with the
/// cursor at the match.
fn openSearchResult(self: *App, index: usize) !void {
    const match = self.search_panel.matches.items[index];
    try self.openAt(self.search_panel.filePath(index), match.line - 1, match.column);
}

/// LiteFindPlugin::find and ::replace.
fn showFind(self: *App, replace_mode: bool) !void {
    if (replace_mode) {
        self.find.setReplaceMode(true);
    } else if (!self.find.visible) {
        self.find.setReplaceMode(false);
    }
    var seed: std.ArrayList(u8) = .empty;
    defer seed.deinit(self.allocator);
    try self.editor.findSeed(&seed);
    try self.find.show(seed.items);
    self.focus = .find;
}

fn hideFind(self: *App) void {
    self.find.hide();
    if (self.focus == .find) self.focus = .editor;
}

/// FindEditor::findNext / findPrev. The find field keeps the focus if it
/// had it; otherwise the editor gets it.
fn findNext(self: *App, backward: bool) !void {
    if (!self.find.hasPattern()) return;
    const keep_focus = self.focus == .find and self.find.field == .find;
    const found = if (self.find.finder) |*finder| try self.editor.findNext(finder, backward, self.find.wrap_around) else null;
    if (found != null) {
        try self.find.setStatus(.normal, "Ln:{d} Col:{d}", .{ self.editor.row + 1, try self.editor.characterColumn() + 1 });
    } else {
        try self.find.setStatus(.failure, "Not found", .{});
    }
    if (!keep_focus) self.focus = .editor;
}

/// FindEditor::replace / replaceAll. The replace field keeps the focus if
/// it had it; otherwise the editor gets it.
fn replace(self: *App, all: bool) !void {
    if (!self.find.hasPattern()) return;
    const keep_focus = self.focus == .find and self.find.field == .replace;
    defer if (!keep_focus) {
        self.focus = .editor;
    };
    const finder = if (self.find.finder) |*f| f else {
        if (all) try self.find.setStatus(.normal, "Replace:0", .{});
        return;
    };
    const result = try self.editor.replace(finder, self.find.replaceText(), self.find.wrap_around, if (all) null else 1);
    if (all) return self.find.setStatus(.normal, "Replace:{d}", .{result.replaced});
    switch (result.next) {
        .none => {},
        .found => try self.find.setStatus(.normal, "Ln:{d} Col:{d}", .{ self.editor.row + 1, try self.editor.characterColumn() + 1 }),
        .not_found => try self.find.setStatus(.failure, "Not found", .{}),
    }
}

// ---------------------------------------------------------------------------
// Tabs (LiteIDE EditorManager)
// ---------------------------------------------------------------------------

fn setCurrent(self: *App, index: usize) void {
    self.current = index;
    self.editor = self.editors.items[index];
}

/// EditorManager::setCurrentEditor: switching to another editor first adds
/// the current one's position to the navigation history, unless the switch
/// comes from going back or forward.
fn switchTo(self: *App, index: usize, record: bool) void {
    if (record and self.editors.items[index] != self.editor) self.addHistory(self.editor, null);
    self.setCurrent(index);
}

/// EditorManager::gotoNextTab / gotoPrevTab.
fn switchTab(self: *App, forward: bool) void {
    const count = self.editors.items.len;
    const index = if (forward) (self.current + 1) % count else (self.current + count - 1) % count;
    self.switchTo(index, true);
    self.focus = .editor;
}

fn newEditor(self: *App) !*Editor {
    const editor = try self.allocator.create(Editor);
    errdefer self.allocator.destroy(editor);
    editor.* = try Editor.init(self.allocator);
    editor.clipboard = self.editor_clipboard;
    editor.width_method = self.editor_width_method;
    editor.keymap = &self.keymap;
    editor.options = &self.editor_options;
    return editor;
}

fn destroyEditor(self: *App, editor: *Editor) void {
    inline for (.{ &self.definition_request, &self.symbols_request, &self.signature_request }) |request| {
        if (request.*) |r| if (r.editor == editor) {
            request.* = null;
        };
    }
    if (self.signature_tip) |tip| if (tip.editor == editor) self.hideSignatureTip();
    if (std.mem.indexOfScalar(*Editor, self.close_queue.items, editor)) |i| _ = self.close_queue.orderedRemove(i);
    switch (self.context_target) {
        .tab => |tab| if (tab == editor) {
            self.context_target = .none;
            self.context_menu.hide();
        },
        else => {},
    }
    self.closeDocument(editor);
    editor.deinit();
    self.allocator.destroy(editor);
}

/// The tab of an open file, comparing resolved paths
/// (EditorManager::findEditor).
fn findEditor(self: *App, path: []const u8) !?usize {
    for (self.editors.items, 0..) |editor, i| {
        if (editor.path) |open_path| if (try self.samePath(open_path, path)) return i;
    }
    return null;
}

/// The empty, untitled tab zedit starts with; opening a file takes its
/// place, since LiteIDE starts without any editor.
fn isPristine(editor: *Editor) bool {
    return editor.path == null and !editor.modified and editor.rope.len() == 0;
}

/// EditorManager::openEditor: switches to the file's tab, or opens it in a
/// new tab at the end. Returns false if it could not be opened. `record`
/// is false when going back or forward.
fn openTab(self: *App, path: []const u8, record: bool) !bool {
    if (try self.findEditor(path)) |index| {
        self.switchTo(index, record);
        return true;
    }
    const editor = try self.newEditor();
    editor.open(self.io, path) catch |err| {
        self.destroyEditor(editor);
        self.output.print(.err, "Cannot open {s}: {s}", .{ path, @errorName(err) });
        return false;
    };
    if (self.editors.items.len == 1 and isPristine(self.editors.items[0])) {
        // Untitled, so there is no position to add to the history.
        self.destroyEditor(self.editors.items[0]);
        self.editors.items[0] = editor;
        self.setCurrent(0);
    } else {
        self.editors.append(self.allocator, editor) catch |err| {
            self.destroyEditor(editor);
            return err;
        };
        self.switchTo(self.editors.items.len - 1, record);
    }
    return true;
}

/// EditorManager::closeEditor: asks first if the file has unsaved changes.
fn closeEditor(self: *App, index: usize) !void {
    const editor = self.editors.items[index];
    if (editor.modified) {
        self.setCurrent(index);
        self.focus = .editor;
        self.prompt = .{ .save_changes = .{ .editor = editor, .reason = .close } };
        return;
    }
    try self.removeEditor(index);
}

/// Removes a tab; the tab to its right (or else its left) becomes current,
/// as QTabBar selects. The last tab is replaced by an untitled one.
fn removeEditor(self: *App, index: usize) !void {
    if (self.editors.items.len == 1) {
        const replacement = try self.newEditor();
        self.destroyEditor(self.editors.items[0]);
        self.editors.items[0] = replacement;
        self.setCurrent(0);
        return;
    }
    // The tab widget switches to the next tab while the closing editor is
    // still current, so its position goes into the history.
    if (self.editors.items[index] == self.editor) self.addHistory(self.editor, null);
    const editor = self.editors.orderedRemove(index);
    self.destroyEditor(editor);
    self.setCurrent(@min(index, self.editors.items.len - 1));
}

// ---------------------------------------------------------------------------
// Navigation history (LiteIDE EditorManager)
// ---------------------------------------------------------------------------

/// The current editor's cursor changes may add a position; see
/// Editor.takeNavigationState.
fn trackNavigation(self: *App) void {
    const state = self.editor.takeNavigationState() orelse return;
    self.addHistory(self.editor, state);
}

/// EditorManager::addNavigationHistory: inserts at the current position;
/// the same location twice in a row is kept once, and the history stays
/// under 100 entries.
fn addHistory(self: *App, editor: *Editor, saved: ?Editor.ViewState) void {
    if (editor != self.editor) return;
    const path = editor.path orelse return;
    const state = saved orelse editor.viewState();
    self.history_position = @min(self.history_position, self.history.items.len);
    if (self.history_position > 0) {
        const previous = self.history.items[self.history_position - 1];
        if (std.mem.eql(u8, previous.path, path) and previous.state.eql(state)) return;
    }
    const owned = self.allocator.dupe(u8, path) catch return;
    self.history.insert(self.allocator, self.history_position, .{ .path = owned, .state = state }) catch {
        self.allocator.free(owned);
        return;
    };
    self.history_position += 1;
    while (self.history.items.len >= 100) {
        if (self.history_position > 50) {
            self.allocator.free(self.history.orderedRemove(0).path);
            self.history_position -= 1;
        } else {
            self.allocator.free(self.history.pop().?.path);
        }
    }
}

/// EditorManager::updateCurrentPositionInNavigationHistory.
fn updateCurrentHistoryPosition(self: *App) !void {
    const path = self.editor.path orelse return;
    const state = self.editor.viewState();
    if (self.history_position < self.history.items.len) {
        const location = &self.history.items[self.history_position];
        if (!std.mem.eql(u8, location.path, path)) {
            const owned = try self.allocator.dupe(u8, path);
            self.allocator.free(location.path);
            location.path = owned;
        }
        location.state = state;
    } else {
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.history.append(self.allocator, .{ .path = owned, .state = state });
    }
}

/// EditorManager::goBack: a location whose file cannot be opened is
/// dropped.
fn goBack(self: *App) !void {
    try self.updateCurrentHistoryPosition();
    if (self.history_position == 0) return;
    self.history_position -= 1;
    const location = self.history.items[self.history_position];
    if (try self.openTab(location.path, false)) {
        try self.editor.restoreViewState(location.state);
        self.focus = .editor;
    } else {
        self.allocator.free(self.history.orderedRemove(self.history_position).path);
    }
}

/// EditorManager::goForward.
fn goForward(self: *App) !void {
    try self.updateCurrentHistoryPosition();
    if (self.history_position + 1 >= self.history.items.len) return;
    self.history_position += 1;
    const location = self.history.items[self.history_position];
    if (!try self.openTab(location.path, false)) return;
    try self.editor.restoreViewState(location.state);
    self.focus = .editor;
}

fn answerPrompt(self: *App, key: Key) !void {
    switch (self.prompt.?) {
        .save_changes => |question| try self.answerSaveChanges(key, question.editor, question.reason),
        .replace => try self.answerReplace(key),
        .disk_modified => |editor| try self.answerDiskModified(key, editor),
        .disk_deleted => |editor| try self.answerDiskDeleted(key, editor),
        // A message box with OK.
        .about, .message => if (key.matchesAny(&.{ Key.enter, Key.kp_enter, Key.escape, Key.space, 'o' }, .{})) {
            self.prompt = null;
        },
        // QMessageBox::question with No as the default button.
        .confirm_file => |file_action| if (key.matches('y', .{})) {
            self.prompt = null;
            try self.removeConfirmed(file_action);
        } else if (key.matchesAny(&.{ 'n', Key.escape, Key.enter, Key.kp_enter }, .{})) {
            self.prompt = null;
        },
        .paste_conflict => try self.answerPasteConflict(key),
    }
}

// ---------------------------------------------------------------------------
// Files changed outside zedit (LiteIDE FileManager)
// ---------------------------------------------------------------------------

/// Watches the open files and the tree's loaded folders.
fn syncWatches(self: *App) !void {
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(self.allocator);
    for (self.editors.items) |editor| {
        if (editor.path) |path| try files.append(self.allocator, path);
    }
    var directories: std.ArrayList([]const u8) = .empty;
    defer directories.deinit(self.allocator);
    try self.tree.loadedDirectories(&directories);
    if (self.watcher.watching(.file, files.items) and self.watcher.watching(.directory, directories.items)) return;
    try self.watcher.setWatches(files.items, directories.items);
    try self.watcher.start();
}

fn pollWatcher(self: *App) !void {
    var files: std.ArrayList([]u8) = .empty;
    defer {
        for (files.items) |path| self.allocator.free(path);
        files.deinit(self.allocator);
    }
    var directories: std.ArrayList([]u8) = .empty;
    defer {
        for (directories.items) |path| self.allocator.free(path);
        directories.deinit(self.allocator);
    }
    try self.watcher.takeChanges(&files, &directories);
    // The folder view follows the file system.
    if (directories.items.len > 0) self.refreshTree();
    // FileManager::fileChanged
    for (files.items) |*path| {
        const known = for (self.disk_changes.items) |queued| {
            if (std.mem.eql(u8, queued, path.*)) break true;
        } else false;
        if (known) continue;
        try self.disk_changes.append(self.allocator, path.*);
        path.* = &.{};
    }
}

fn editorWithPath(self: *App, path: []const u8) ?*Editor {
    for (self.editors.items) |editor| {
        if (editor.path) |open_path| if (std.mem.eql(u8, open_path, path)) return editor;
    }
    return null;
}

/// FileManager::checkForReload, one file at a time: each question waits
/// for its answer, and the next file is checked afterwards.
fn checkDiskChanges(self: *App) !void {
    while (self.prompt == null and !self.path_prompt.visible) {
        if (self.disk_changes.items.len == 0) {
            self.reload_all = false;
            self.close_all = false;
            return;
        }
        const path = self.disk_changes.orderedRemove(0);
        defer self.allocator.free(path);
        const editor = self.editorWithPath(path) orelse continue;
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                // FileManager: with auto reload, only a modified file asks.
                if (self.close_all or (self.general_options.auto_reload and !editor.modified)) {
                    try self.closeDeletedEditor(editor);
                } else {
                    self.setCurrent(std.mem.indexOfScalar(*Editor, self.editors.items, editor).?);
                    self.prompt = .{ .disk_deleted = editor };
                }
                continue;
            },
            else => continue,
        };
        const disk = editor.disk orelse continue;
        // Compared with the last loaded or saved file, not the buffer.
        if (stat.size == disk.size) {
            if (Editor.hashFile(self.io, path)) |hash| {
                if (hash == disk.hash) {
                    editor.disk.?.mtime = stat.mtime.nanoseconds;
                    continue;
                }
            } else |_| {}
        }
        if (stat.mtime.nanoseconds <= disk.mtime) continue;
        if (self.reload_all or (self.general_options.auto_reload and !editor.modified)) {
            self.reloadEditor(editor);
        } else {
            self.setCurrent(std.mem.indexOfScalar(*Editor, self.editors.items, editor).?);
            self.prompt = .{ .disk_modified = editor };
        }
    }
}

fn reloadEditor(self: *App, editor: *Editor) void {
    editor.reload(self.io) catch |err| {
        self.output.print(.err, "Reloading {s} failed: {s}", .{ editor.displayName(), @errorName(err) });
        return;
    };
    self.output.print(.info, "Reloaded {s}", .{editor.displayName()});
}

/// EditorManager::closeEditor, which asks about unsaved changes first.
fn closeDeletedEditor(self: *App, editor: *Editor) !void {
    const index = std.mem.indexOfScalar(*Editor, self.editors.items, editor) orelse return;
    try self.closeEditor(index);
}

const DiskAnswer = enum { yes, yes_to_all, no };

/// Yes, Yes to All and No; Enter is the question's default button.
fn diskAnswer(key: Key, default: DiskAnswer) ?DiskAnswer {
    if (key.matches('y', .{})) return .yes;
    if (key.matches('a', .{})) return .yes_to_all;
    if (key.matchesAny(&.{ 'n', Key.escape }, .{})) return .no;
    if (key.codepoint == Key.enter or key.codepoint == Key.kp_enter) return default;
    return null;
}

fn answerDiskModified(self: *App, key: Key, editor: *Editor) !void {
    const answer = diskAnswer(key, .yes_to_all) orelse return;
    self.prompt = null;
    if (std.mem.indexOfScalar(*Editor, self.editors.items, editor) == null) return;
    if (answer == .yes_to_all) self.reload_all = true;
    if (answer != .no) self.reloadEditor(editor);
}

fn answerDiskDeleted(self: *App, key: Key, editor: *Editor) !void {
    const answer = diskAnswer(key, .no) orelse return;
    self.prompt = null;
    if (answer == .yes_to_all) self.close_all = true;
    if (answer != .no) try self.closeDeletedEditor(editor);
}

fn answerSaveChanges(self: *App, key: Key, editor: *Editor, reason: Then) !void {
    const Answer = enum { save, no, cancel };
    const answer: Answer = if (key.matchesAny(&.{ 's', 'y' }, .{}) or key.codepoint == Key.enter)
        .save
    else if (key.matches('n', .{}))
        .no
    else if (key.matchesAny(&.{ 'c', Key.escape }, .{}))
        .cancel
    else
        return;
    self.prompt = null;
    switch (answer) {
        .cancel => {
            if (reason == .quit) self.output.print(.info, "Quit canceled.", .{});
            // EditorManager closes the other tabs of a tab menu item.
            if (reason == .close_queue) {
                _ = self.close_queue.orderedRemove(0);
                try self.continueCloseQueue();
            }
            return;
        },
        .save => {
            // An untitled file needs a name first; closing or quitting goes
            // on once it is saved.
            if (editor.path == null) return self.showSaveAs(editor, reason);
            editor.save(self.io) catch |err| {
                self.output.print(.err, "Saving {s} failed: {s}", .{ editor.displayName(), @errorName(err) });
                return;
            };
            self.output.print(.success, "Saved {s}", .{editor.displayName()});
        },
        .no => {},
    }
    try self.continueAfterSave(editor, reason);
}

fn continueAfterSave(self: *App, editor: *Editor, then: Then) !void {
    const index = std.mem.indexOfScalar(*Editor, self.editors.items, editor) orelse return;
    switch (then) {
        .none => {},
        .close => try self.removeEditor(index),
        .close_all => {
            self.close_all_remaining -= 1;
            try self.removeEditor(index);
            try self.continueCloseAll();
        },
        .save_all => {
            self.save_all_next = index + 1;
            try self.continueSaveAll();
        },
        .quit => {
            self.quit_next = index + 1;
            self.continueQuit();
        },
        .close_queue => {
            _ = self.close_queue.orderedRemove(0);
            try self.removeEditor(index);
            try self.continueCloseQueue();
        },
    }
}

/// NewFileDialog's overwrite question has Yes, No and Abort; No skips the
/// file, so nothing is created. QFileDialog's has Yes and No.
fn answerReplace(self: *App, key: Key) !void {
    const yes = key.matches('y', .{}) or key.codepoint == Key.enter;
    const no = key.matches('n', .{});
    const abort = key.matches(Key.escape, .{}) or (self.path_purpose == .new_file and key.matches('a', .{}));
    if (!yes and !no and !abort) return;
    self.prompt = null;
    if (yes) return self.writePath();
    if (no and self.path_purpose == .new_file) self.path_prompt.fail("No files could be created.", .{});
}

// ---------------------------------------------------------------------------
// New File and Save As
// ---------------------------------------------------------------------------

/// The folder new files start in: the open file's (FileManager::newFile),
/// or else the first open folder, or else the home folder.
fn newFileFolder(self: *App, arena: Allocator) ![]const u8 {
    const folder = self.editorDir() orelse if (self.tree.roots.items.len > 0) self.tree.roots.items[0].path else self.home_dir;
    if (folder.len == 0) return "";
    if (std.mem.eql(u8, folder, ".")) return "";
    return std.fmt.allocPrint(arena, "{s}{s}", .{ folder, if (std.mem.endsWith(u8, folder, "/")) "" else "/" });
}

fn showNewFile(self: *App) !void {
    const folder = try self.newFileFolder(self.allocator);
    defer if (folder.len > 0) self.allocator.free(folder);
    self.path_purpose = .new_file;
    self.path_editor = null;
    self.path_then = .none;
    try self.path_prompt.show(" New File ", folder, .files);
}

/// EditorManager::saveEditorAs; LiteIDE has no untitled files, zedit asks
/// for their name here too.
fn showSaveAs(self: *App, editor: *Editor, then: Then) !void {
    const folder = try self.newFileFolder(self.allocator);
    defer if (folder.len > 0) self.allocator.free(folder);
    self.path_purpose = .save_as;
    self.path_editor = editor;
    self.path_then = then;
    try self.path_prompt.show(" Save As ", editor.path orelse folder, .files);
}

fn cancelPath(self: *App) void {
    self.path_prompt.hide();
    if (self.path_then == .quit) self.output.print(.info, "Quit canceled.", .{});
    self.path_editor = null;
    self.path_then = .none;
}

/// The folder Open File and Open Folder start in, with a separator.
fn initPath(self: *App) ![]const u8 {
    const start = self.init_path orelse self.home_dir;
    if (start.len == 0) return "";
    return std.fmt.allocPrint(self.allocator, "{s}{s}", .{ start, if (std.mem.endsWith(u8, start, "/")) "" else "/" });
}

fn setInitPath(self: *App, folder: []const u8) !void {
    const copy = try self.allocator.dupe(u8, folder);
    if (self.init_path) |old| self.allocator.free(old);
    self.init_path = copy;
}

/// FileManager::openFiles, with a path popup for the file dialog.
fn showOpenFile(self: *App) !void {
    const initial = try self.initPath();
    defer if (initial.len > 0) self.allocator.free(initial);
    self.path_purpose = .open_file;
    self.path_editor = null;
    self.path_then = .none;
    try self.path_prompt.show(" Open File ", initial, .files);
}

/// FileManager::openFolder, with a path popup for the folder dialog.
pub fn showOpenFolder(self: *App) !void {
    const initial = try self.initPath();
    defer if (initial.len > 0) self.allocator.free(initial);
    self.path_purpose = .open_folder;
    self.path_editor = null;
    self.path_then = .none;
    try self.path_prompt.show(" Open Folder ", initial, .folders);
}

fn acceptOpenFile(self: *App, path: []const u8) !void {
    const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch |err| {
        self.path_prompt.fail("{s}: {s}", .{ path, @errorName(err) });
        return;
    };
    if (stat.kind == .directory) {
        self.path_prompt.fail("{s} is a directory.", .{path});
        return;
    }
    const copy = try self.allocator.dupe(u8, path);
    defer self.allocator.free(copy);
    if (!try self.openFile(copy)) return;
    self.path_prompt.hide();
    const real = std.Io.Dir.cwd().realPathFileAlloc(self.io, copy, self.allocator) catch return;
    defer self.allocator.free(real);
    if (std.fs.path.dirname(real)) |folder| try self.setInitPath(folder);
}

/// Adds a folder to the folder view; false with the reason in `message`.
pub fn openFolder(self: *App, path: []const u8) !bool {
    self.tree.addFolder(self.io, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // MultiFolderWindow::addFolderList ignores a folder already open.
        error.AlreadyOpen => return true,
        error.NotADirectory => {
            self.path_prompt.fail("{s} is not a folder.", .{path});
            return false;
        },
        else => {
            self.path_prompt.fail("{s}: {s}", .{ path, @errorName(err) });
            return false;
        },
    };
    // The next Open Folder starts in the parent folder.
    const real = std.Io.Dir.cwd().realPathFileAlloc(self.io, path, self.allocator) catch return true;
    defer self.allocator.free(real);
    if (std.fs.path.dirname(real)) |parent| try self.setInitPath(parent);
    return true;
}

pub fn closeFolder(self: *App, index: usize) !void {
    try self.tree.closeFolder(index);
    if (self.tree.roots.items.len == 0 and self.focus == .tree) self.focus = .editor;
}

pub fn closeAllFolders(self: *App) void {
    self.tree.closeAllFolders();
    if (self.focus == .tree) self.focus = .editor;
}

fn acceptPath(self: *App) !void {
    const path = self.path_prompt.path();
    if (self.path_purpose == .open_file) return self.acceptOpenFile(path);
    if (self.path_purpose == .open_folder) {
        if (try self.openFolder(path)) {
            self.path_prompt.hide();
            self.focus = .tree;
        }
        return;
    }
    if (self.path_purpose == .save_as) {
        const editor = self.path_editor.?;
        // EditorManager::saveEditorAs does nothing for the same file.
        if (editor.path) |current| if (try self.samePath(current, path)) {
            self.path_prompt.hide();
            return;
        };
    }
    if (try self.findEditor(path)) |index| {
        if (self.path_purpose == .new_file or self.editors.items[index] != self.path_editor) {
            self.path_prompt.fail("{s} is open in another tab; close it first.", .{path});
            return;
        }
    }
    const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return self.writePath(),
        else => {
            self.path_prompt.fail("{s}: {s}", .{ path, @errorName(err) });
            return;
        },
    };
    if (stat.kind == .directory) {
        self.path_prompt.fail("{s} is a directory.", .{path});
        return;
    }
    self.prompt = .replace;
}

fn writePath(self: *App) !void {
    const path = try self.allocator.dupe(u8, self.path_prompt.path());
    defer self.allocator.free(path);
    switch (self.path_purpose) {
        .open_file, .open_folder => unreachable,
        .new_file => {
            const cwd = std.Io.Dir.cwd();
            // NewFileDialog::accept creates the location.
            if (std.fs.path.dirname(path)) |folder| {
                cwd.createDirPath(self.io, folder) catch {
                    self.path_prompt.fail("Could not create the target directory: {s}", .{folder});
                    return;
                };
            }
            const file = cwd.createFile(self.io, path, .{}) catch |err| {
                self.path_prompt.fail("Could not create {s}: {s}", .{ path, @errorName(err) });
                return;
            };
            file.close(self.io);
            self.path_prompt.hide();
            self.refreshTree();
            _ = try self.openFile(path);
        },
        .save_as => {
            const editor = self.path_editor.?;
            editor.saveAs(self.io, path) catch |err| {
                switch (err) {
                    error.FileNotFound => self.path_prompt.fail("The folder of {s} does not exist.", .{path}),
                    else => self.path_prompt.fail("Saving {s} failed: {s}", .{ path, @errorName(err) }),
                }
                return;
            };
            self.path_prompt.hide();
            self.output.print(.success, "Saved {s}", .{editor.displayName()});
            self.refreshTree();
            const then = self.path_then;
            self.path_editor = null;
            self.path_then = .none;
            try self.continueAfterSave(editor, then);
        },
    }
}

/// LiteIDE's tree follows the file system; zedit's is read again after it
/// creates a file.
fn refreshTree(self: *App) void {
    self.tree.refresh(self.io) catch |err| {
        self.output.print(.err, "Refreshing the file tree failed: {s}", .{@errorName(err)});
    };
}

/// Returns false if the file could not be opened.
pub fn openFile(self: *App, path: []const u8) !bool {
    const already_open = try self.findEditor(path) != null;
    if (!try self.openTab(path, true)) return false;
    self.focus = .editor;
    if (already_open) return true;
    self.output.print(.info, "Opened {s} ({d} lines, {s}, {s})", .{
        path,
        self.editor.rope.lineCount(),
        self.editor.line_ending.name(),
        self.editor.indent.name(),
    });
    return true;
}

/// EditorManager::saveEditor saves only a modified file.
fn save(self: *App) !void {
    if (self.editor.path == null) return self.showSaveAs(self.editor, .none);
    if (!self.editor.modified) return;
    try self.editor.save(self.io);
    self.output.print(.success, "Saved {s}", .{self.editor.displayName()});
}

/// MainWindow::closeEvent: every file with unsaved changes is asked about
/// (closeAllEditors); Cancel stops quitting.
fn requestQuit(self: *App) void {
    if (self.runner.running and !self.quit_confirmation_pending) {
        self.quit_confirmation_pending = true;
        self.output.print(.warning, "zig build is running. Press Ctrl+Q again to stop it and quit.", .{});
        return;
    }
    self.quit_next = 0;
    self.continueQuit();
}

fn continueQuit(self: *App) void {
    while (self.quit_next < self.editors.items.len) : (self.quit_next += 1) {
        const editor = self.editors.items[self.quit_next];
        if (editor.modified) {
            self.setCurrent(self.quit_next);
            self.focus = .editor;
            self.prompt = .{ .save_changes = .{ .editor = editor, .reason = .quit } };
            return;
        }
    }
    self.should_quit = true;
}

// ---------------------------------------------------------------------------
// Language servers
// ---------------------------------------------------------------------------

const LspPosition = struct { line: usize, character: usize };

const LspRequest = struct { generation: u64, editor: *Editor };

const SignatureTip = struct {
    editor: *Editor,
    /// The cursor it was asked at; the tip shows below it.
    row: usize,
    col: usize,
    /// Owned.
    text: []u8,
};
const LspRange = struct { start: LspPosition, end: LspPosition };
const RangeChange = struct { range: LspRange, text: []const u8 };
const FullChange = struct { text: []const u8 };
const DocumentId = struct { uri: []const u8 };

/// Brings every open file's document on the language servers up to date:
/// opens, changes, saves and closes documents and asks for highlighting.
fn syncLsp(self: *App) !void {
    for (self.editors.items) |editor| try self.syncDocument(editor);
}

fn syncDocument(self: *App, editor: *Editor) !void {
    const server = LspServer.forLanguage(editor.language);
    // A file saved under another name or language is a new document.
    if (editor.lsp.uri != null) {
        const same_path = if (editor.path) |path| std.mem.eql(u8, path, editor.lsp.path.?) else false;
        if (!same_path or server == null or @backingInt(server.?) != editor.lsp.server) self.closeDocument(editor);
    }
    const kind = server orelse return;
    const path = editor.path orelse return;
    const client = self.lsp_clients.getPtr(kind);
    if (client.state == .stopped) try self.startServer(kind, path);
    if (client.state != .ready) return;

    if (editor.lsp.uri == null) {
        const absolute = std.Io.Dir.cwd().realPathFileAlloc(self.io, path, self.allocator) catch return;
        defer self.allocator.free(absolute);
        const uri = try LspClient.pathToUri(self.allocator, absolute);
        errdefer self.allocator.free(uri);
        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        try editor.appendText(&text);
        try client.notify("textDocument/didOpen", .{ .textDocument = .{
            .uri = uri,
            .languageId = languageId(editor.language),
            .version = editor.version,
            .text = text.items,
        } });
        editor.lsp.uri = uri;
        editor.lsp.path = path_copy;
        editor.lsp.server = @backingInt(kind);
        editor.lsp.clearChanges(self.allocator);
        editor.lsp.resync = false;
        editor.lsp.saves_sent = editor.saves;
        editor.lsp.tokens_wanted = true;
    } else if (editor.lsp.resync or editor.lsp.changes.items.len > 0) {
        try self.sendChanges(client, editor);
        editor.lsp.tokens_wanted = true;
    }
    const document: DocumentId = .{ .uri = editor.lsp.uri.? };
    if (editor.lsp.saves_sent != editor.saves) {
        try client.notify("textDocument/didSave", .{ .textDocument = document });
        editor.lsp.saves_sent = editor.saves;
    }
    if (editor.lsp.tokens_wanted and !editor.lsp.tokens_pending and client.token_categories != null) {
        const uri = try self.allocator.dupe(u8, document.uri);
        errdefer self.allocator.free(uri);
        try client.request("textDocument/semanticTokens/full", .{ .textDocument = document }, .{
            .semantic_tokens = .{ .uri = uri, .version = editor.version },
        });
        editor.lsp.tokens_pending = true;
        editor.lsp.tokens_wanted = false;
    }
}

fn sendChanges(self: *App, client: *LspClient, editor: *Editor) !void {
    const document = .{ .uri = editor.lsp.uri.?, .version = editor.version };
    if (editor.lsp.resync or client.sync != .incremental) {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        try editor.appendText(&text);
        const changes = [_]FullChange{.{ .text = text.items }};
        try client.notify("textDocument/didChange", .{ .textDocument = document, .contentChanges = &changes });
    } else {
        const changes = try self.allocator.alloc(RangeChange, editor.lsp.changes.items.len);
        defer self.allocator.free(changes);
        const utf8 = client.encoding == .utf8;
        for (editor.lsp.changes.items, changes) |change, *out| {
            out.* = .{
                .range = .{
                    .start = .{ .line = change.start.line, .character = if (utf8) change.start.byte else change.start.utf16 },
                    .end = .{ .line = change.end.line, .character = if (utf8) change.end.byte else change.end.utf16 },
                },
                .text = change.text,
            };
        }
        try client.notify("textDocument/didChange", .{ .textDocument = document, .contentChanges = changes });
    }
    editor.lsp.clearChanges(self.allocator);
    editor.lsp.resync = false;
}

/// Tells the server the file is no longer open and drops its highlighting.
fn closeDocument(self: *App, editor: *Editor) void {
    const uri = editor.lsp.uri orelse return;
    const client = self.lsp_clients.getPtr(@fromBackingInt(@intCast(editor.lsp.server)));
    if (client.state == .ready) client.notify("textDocument/didClose", .{ .textDocument = DocumentId{ .uri = uri } }) catch {};
    editor.lsp.deinit(self.allocator);
    editor.semantic_tokens.clearRetainingCapacity();
    editor.clearDiagnostics();
}

/// Starts a server for `file`: in the open folder that holds it, or else
/// in its own folder.
fn startServer(self: *App, kind: LspServer, file: []const u8) !void {
    const client = self.lsp_clients.getPtr(kind);
    const real_file = try std.Io.Dir.cwd().realPathFileAlloc(self.io, file, self.allocator);
    defer self.allocator.free(real_file);
    var root: []const u8 = std.fs.path.dirname(real_file) orelse real_file;
    var folder_buffer: ?[:0]u8 = null;
    defer if (folder_buffer) |buffer| self.allocator.free(buffer);
    for (self.tree.roots.items) |folder| {
        const real = std.Io.Dir.cwd().realPathFileAlloc(self.io, folder.path, self.allocator) catch continue;
        if (std.mem.startsWith(u8, real_file, real) and real_file.len > real.len and std.fs.path.isSep(real_file[real.len])) {
            folder_buffer = real;
            root = real;
            break;
        }
        self.allocator.free(real);
    }
    try client.start(root);
    if (client.state == .failed) self.reportServerFailure(kind);
}

fn reportServerFailure(self: *App, kind: LspServer) void {
    const client = self.lsp_clients.getPtr(kind);
    self.output.print(.warning, "{s}: {s}; {s} files are not highlighted.", .{ client.command, client.failure, kind.languageName() });
}

fn languageId(language: syntax.Language) []const u8 {
    return switch (language) {
        .zig => "zig",
        .c => "c",
        .cpp => "cpp",
        .plain => "plaintext",
    };
}

fn pollLsp(self: *App) !void {
    for (&self.lsp_clients.values, 0..) |*client, index| {
        const kind: LspServer = @fromBackingInt(@intCast(index));
        defer {
            for (self.lsp_events.items) |event| event.deinit(self.allocator);
            self.lsp_events.clearRetainingCapacity();
        }
        try client.poll(&self.lsp_events);
        for (self.lsp_events.items) |event| switch (event) {
            .ready => {},
            .failed => {
                self.reportServerFailure(kind);
                for (self.editors.items) |editor| {
                    if (editor.lsp.uri != null and editor.lsp.server == index) {
                        editor.lsp.deinit(self.allocator);
                        editor.semantic_tokens.clearRetainingCapacity();
                        editor.clearDiagnostics();
                    }
                }
            },
            .completion => |completion| try self.completionAnswered(completion.generation, completion.result),
            .definition => |answer| if (self.takeRequest(&self.definition_request, answer.generation)) |editor| {
                try self.definitionAnswered(editor, answer.result);
            },
            .document_symbol => |answer| if (self.takeRequest(&self.symbols_request, answer.generation)) |editor| {
                if (editor == self.editor and self.quick_open.visible) try self.quick_open.setSymbols(answer.result);
            },
            .signature_help => |answer| if (self.takeRequest(&self.signature_request, answer.generation)) |editor| {
                try self.signatureAnswered(editor, answer.result);
            },
            .diagnostics => |diagnostics| for (self.editors.items) |editor| {
                const uri = editor.lsp.uri orelse continue;
                if (editor.lsp.server != index or !std.mem.eql(u8, uri, diagnostics.uri)) continue;
                try self.setDiagnostics(editor, diagnostics.items);
                break;
            },
            .semantic_tokens => |tokens| for (self.editors.items) |editor| {
                const uri = editor.lsp.uri orelse continue;
                if (editor.lsp.server != index or !std.mem.eql(u8, uri, tokens.uri)) continue;
                editor.lsp.tokens_pending = false;
                // Tokens for an older text are dropped and asked for again.
                if (tokens.version == editor.version) {
                    try editor.setSemanticTokens(tokens.data, client.encoding == .utf16, client.*, LspClient.tokenCategory);
                } else {
                    editor.lsp.tokens_wanted = true;
                }
                break;
            },
        };
    }
    try self.syncLsp();
}

/// The editor a request was made in, if `generation` is the last request
/// of its kind; the request is done.
fn takeRequest(self: *App, request: *?LspRequest, generation: u64) ?*Editor {
    _ = self;
    const r = request.* orelse return null;
    if (r.generation != generation) return null;
    request.* = null;
    return r.editor;
}

/// GoplsPlugin::clientNotification: the marks are replaced, and only set
/// while diagnostics are shown.
fn setDiagnostics(self: *App, editor: *Editor, items: []const LspClient.Diagnostic) !void {
    editor.clearDiagnostics();
    if (!self.language_server_options.show_diagnostics) return;
    var marks: std.ArrayList(Editor.Diagnostic) = .empty;
    defer {
        for (marks.items) |mark| self.allocator.free(mark.message);
        marks.deinit(self.allocator);
    }
    try marks.ensureTotalCapacity(self.allocator, items.len);
    for (items) |item| {
        marks.appendAssumeCapacity(.{
            .row = item.line,
            .is_error = item.severity == .err,
            .message = try self.allocator.dupe(u8, item.message),
        });
    }
    try editor.setDiagnostics(marks.items);
    marks.clearRetainingCapacity();
}

// ---------------------------------------------------------------------------
// Go to definition
// ---------------------------------------------------------------------------

/// GoplsPlugin::requestLocations("textDocument/definition").
fn goToDefinition(self: *App) !void {
    const client = self.currentServer() orelse return;
    self.focus = .editor;
    try self.syncDocument(self.editor);
    self.lsp_generation += 1;
    try client.request("textDocument/definition", .{
        .textDocument = DocumentId{ .uri = self.editor.lsp.uri.? },
        .position = try self.serverPosition(client),
    }, .{ .definition = self.lsp_generation });
    self.definition_request = .{ .generation = self.lsp_generation, .editor = self.editor };
}

/// GoplsPlugin::handleLocationResponse: the first location, a Location or
/// a LocationLink's target, is opened with the jump in the navigation
/// history (gotoLine with saveHistory).
fn definitionAnswered(self: *App, editor: *Editor, result: std.json.Value) !void {
    const first: std.json.Value = switch (result) {
        .array => |array| if (array.items.len > 0) array.items[0] else return,
        .object => result,
        else => return,
    };
    if (first != .object) return;
    var uri = first.object.get("uri");
    var start = LspClient.rangeStart(first.object.get("range"));
    if (uri == null) {
        uri = first.object.get("targetUri");
        start = LspClient.rangeStart(first.object.get("targetSelectionRange"));
    }
    const uri_value = uri orelse return;
    if (uri_value != .string) return;
    const position = start orelse return;
    const path = try LspClient.uriToPath(self.allocator, uri_value.string) orelse return;
    defer self.allocator.free(path);
    const utf16 = self.lsp_clients.getPtr(@fromBackingInt(@intCast(editor.lsp.server))).encoding == .utf16;
    // The location is in the server's units for the target file.
    if (editor == self.editor) self.addHistory(self.editor, null);
    if (!try self.openTab(path, true)) return;
    const row = @min(position.line, self.editor.lineCount() - 1);
    const offset = try self.editor.offsetOfPosition(row, position.character, utf16);
    const line_start = try self.editor.offsetOfPosition(row, 0, false);
    try self.editor.goTo(row, offset - line_start);
    self.focus = .editor;
}

// ---------------------------------------------------------------------------
// Signature help
// ---------------------------------------------------------------------------

/// GoplsPlugin::editorContentsChanged: after a change that leaves '(' or
/// ',' before the cursor, the signature is asked for.
fn signatureAfterChange(self: *App, version_before: i64) !void {
    if (self.editor.version == version_before) return;
    const client = self.currentServer() orelse return;
    const before = try self.editor.textBeforeCursor();
    if (before.len == 0) return;
    const previous = before[before.len - 1];
    if (previous != '(' and previous != ',') return;
    try self.syncDocument(self.editor);
    self.lsp_generation += 1;
    try client.request("textDocument/signatureHelp", .{
        .textDocument = DocumentId{ .uri = self.editor.lsp.uri.? },
        .position = try self.serverPosition(client),
        .context = .{ .triggerKind = 2, .triggerCharacter = before[before.len - 1 ..], .isRetrigger = false },
    }, .{ .signature_help = self.lsp_generation });
    self.signature_request = .{ .generation = self.lsp_generation, .editor = self.editor };
}

/// GoplsPlugin::handleHintResponse: the first signature's label and its
/// documentation, cut to ten lines; nothing hides the tip.
fn signatureAnswered(self: *App, editor: *Editor, result: std.json.Value) !void {
    self.hideSignatureTip();
    if (editor != self.editor or result != .object) return;
    const signatures = result.object.get("signatures") orelse return;
    if (signatures != .array or signatures.array.items.len == 0) return;
    const signature = signatures.array.items[0];
    if (signature != .object) return;
    const label = signature.object.get("label") orelse return;
    if (label != .string) return;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(self.allocator);
    try text.appendSlice(self.allocator, label.string);
    if (signature.object.get("documentation")) |documentation| {
        const doc = try lsp_text.markupText(self.allocator, documentation);
        defer self.allocator.free(doc);
        if (doc.len > 0) {
            try text.append(self.allocator, '\n');
            try text.appendSlice(self.allocator, doc);
        }
    }
    if (text.items.len == 0) return;
    self.signature_tip = .{
        .editor = editor,
        .row = editor.row,
        .col = editor.col,
        .text = try text.toOwnedSlice(self.allocator),
    };
}

fn hideSignatureTip(self: *App) void {
    const tip = self.signature_tip orelse return;
    self.allocator.free(tip.text);
    self.signature_tip = null;
}

/// Keys that only change the modifiers, which leave a QToolTip open.
fn isModifierKey(key: Key) bool {
    return switch (key.codepoint) {
        Key.left_shift, Key.right_shift, Key.left_control, Key.right_control, Key.left_alt, Key.right_alt, Key.left_super, Key.right_super, Key.left_hyper, Key.right_hyper, Key.left_meta, Key.right_meta, Key.caps_lock, Key.num_lock => true,
        else => false,
    };
}

/// The tip under the cursor it was asked at, or above it without room.
fn drawSignatureTip(self: *App, area: vaxis.Window, arena: Allocator) !void {
    const tip = self.signature_tip orelse return;
    if (tip.editor != self.editor or self.focus != .editor) return;
    const cell = try self.editor.screenCell(tip.row, tip.col) orelse return;
    const text = try lsp_text.simpleInfo(arena, tip.text, 10);
    var lines: std.ArrayList([]const u8) = .empty;
    var widest: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const clean = try text_layout.sanitize(arena, line);
        try lines.append(arena, clean);
        widest = @max(widest, text_layout.columnOf(clean, clean.len, self.editor_width_method));
    }
    const width: u16 = @intCast(@min(widest + 2, area.width));
    if (width < 3) return;
    // Lines wider than the screen wrap.
    var rows: usize = 0;
    for (lines.items) |line| rows += wrap.textRows(area, line, width - 2);
    const height: u16 = @intCast(@min(rows + 2, area.height));
    if (height < 3) return;
    const x: i17 = cell.x - area.x_off;
    const below: i17 = cell.y + 1 - area.y_off;
    const y: i17 = if (below + height <= area.height) below else @max(0, cell.y - area.y_off - height);
    const left: u16 = @intCast(std.math.clamp(x, 0, area.width - width));
    const box = area.child(.{
        .x_off = left,
        .y_off = @intCast(std.math.clamp(y, 0, area.height - height)),
        .width = width,
        .height = height,
        .border = .{ .where = .all, .style = self.theme.border },
    });
    box.fill(.{ .style = self.theme.menu });
    var row: u16 = 0;
    for (lines.items) |line| {
        if (row >= box.height) break;
        const line_rows = wrap.textRows(area, line, box.width);
        _ = wrap.printText(box.child(.{ .y_off = row, .height = @min(line_rows, box.height - row) }), line, self.theme.menu);
        row += line_rows;
    }
}

// ---------------------------------------------------------------------------
// Code completion
// ---------------------------------------------------------------------------

/// The server for the current editor, if it is ready and has the file open.
fn currentServer(self: *App) ?*LspClient {
    const kind = LspServer.forLanguage(self.editor.language) orelse return null;
    const client = self.lsp_clients.getPtr(kind);
    if (client.state != .ready or self.editor.lsp.uri == null) return null;
    return client;
}

/// The end of LiteEditorWidget::keyPressEvent: after a key reaches the
/// editor, decides whether the popup filters, opens or closes.
fn completeAfterKey(self: *App, key: Key) !void {
    if (self.currentServer() == null) return self.completion.hide();
    if (try self.editor.cursorInStringOrComment()) return self.completion.hide();
    if (key.mods.ctrl) {
        if (key.text != null) self.completion.hide();
        return;
    }
    if (key.codepoint == Key.tab) return;
    // Qt gives Backspace text too.
    const text: []const u8 = key.text orelse if (key.codepoint == Key.backspace) "\x08" else "";
    if (text.len == 0) return self.completion.hide();

    const prefix = try self.editor.completionPrefix();
    const ends_with_dot = prefix.text.len > 0 and prefix.text[prefix.text.len - 1] == '.';
    const has_modifier = (key.mods.alt or key.mods.super or key.mods.meta or key.mods.hyper) and !ends_with_dot;
    const end_of_word = "~!@#$%^&*()+{}|\"<>?,/;'[]\\-=";
    const ends_word = std.mem.indexOfScalar(u8, end_of_word, text[text.len - 1]) != null;
    if (has_modifier or (prefix.text.len < self.editor_options.completion_prefix_length and !ends_with_dot) or ends_word) return self.completion.hide();
    try self.completeAtCursor(false);
}

/// Shows completions for the word before the cursor: filters the items
/// already there, or asks the server. `force` (Ctrl+Space) always asks.
fn completeAtCursor(self: *App, force: bool) !void {
    const client = self.currentServer() orelse return;
    if (force and try self.editor.cursorInStringOrComment()) return;
    const prefix = try self.editor.completionPrefix();
    const qualifier_end = if (std.mem.lastIndexOfScalar(u8, prefix.text, '.')) |dot| dot + 1 else 0;
    const anchor: CompletionAnchor = .{
        .editor = self.editor,
        .row = self.editor.row,
        .start = prefix.start + qualifier_end,
        .member = qualifier_end > 0,
    };
    const word = prefix.text[qualifier_end..];
    if (!force and !self.completion.incomplete) {
        if (self.completion_items_anchor) |items_anchor| if (items_anchor.eql(anchor)) {
            self.setCompletionOptions();
            return self.completion.filter(word);
        };
    }
    if (!force and self.completion_pending) {
        if (self.completion_anchor) |pending| if (pending.eql(anchor)) return;
    }

    // The server must have the text as it is now.
    try self.syncDocument(self.editor);
    const position = try self.serverPosition(client);
    self.completion_generation += 1;
    try client.request("textDocument/completion", .{
        .textDocument = DocumentId{ .uri = self.editor.lsp.uri.? },
        .position = position,
        .context = if (anchor.member and word.len == 0 and !force)
            CompletionContext{ .triggerKind = 2, .triggerCharacter = "." }
        else
            CompletionContext{ .triggerKind = 1 },
    }, .{ .completion = self.completion_generation });
    self.completion_pending = true;
    self.completion_anchor = anchor;
    self.completion_request_character = position.character;
}

const CompletionContext = struct { triggerKind: u8, triggerCharacter: ?[]const u8 = null };

fn serverPosition(self: *App, client: *LspClient) !LspPosition {
    const editor = self.editor;
    if (client.encoding == .utf8) return .{ .line = editor.row, .character = editor.col };
    return .{ .line = editor.row, .character = Editor.utf16Length(try editor.textBeforeCursor()) };
}

fn completionAnswered(self: *App, generation: u64, result: std.json.Value) !void {
    if (generation != self.completion_generation) return;
    self.completion_pending = false;
    const anchor = self.completion_anchor orelse return;
    if (anchor.editor != self.editor or self.editor.row != anchor.row or self.focus != .editor) return;
    const prefix = try self.editor.completionPrefix();
    const qualifier_end = if (std.mem.lastIndexOfScalar(u8, prefix.text, '.')) |dot| dot + 1 else 0;
    // The cursor left the word.
    if (prefix.start + qualifier_end != anchor.start) return;
    try self.completion.setItems(result, anchor.member);
    self.completion_items_anchor = anchor;
    self.setCompletionOptions();
    try self.completion.filter(prefix.text[qualifier_end..]);
}

/// LiteCompleter::insertCompletion with the server's item: its text edit
/// (or text) replaces the word, snippets are expanded with their first
/// placeholder selected, and the item's additional edits go in the same
/// undo step.
fn acceptCompletion(self: *App) !void {
    const item = self.completion.selectedItem() orelse return;
    const client = self.currentServer() orelse return;
    const anchor = self.completion_items_anchor orelse return;
    const editor = self.editor;
    if (anchor.editor != editor or editor.row != anchor.row) return;
    const utf16 = client.encoding == .utf16;
    const cursor = editor.cursorOffsetPublic();
    const line_start = try editor.offsetOfPosition(editor.row, 0, false);

    var start = line_start + anchor.start;
    var end = cursor;
    if (item.range) |range| if (range.start.line == editor.row and range.end.line == editor.row) {
        const range_start = try editor.offsetOfPosition(range.start.line, range.start.character, utf16);
        if (range_start <= cursor) start = range_start;
        // What the range covers after the cursor when it was asked for.
        if (range.end.character > self.completion_request_character) {
            const after = range.end.character - self.completion_request_character;
            end = try editor.offsetAfterCursor(after, utf16);
        }
    };

    var expanded: Completion.Expanded = if (item.snippet)
        try Completion.expandSnippet(self.allocator, item.text)
    else
        .{ .text = try self.allocator.dupe(u8, item.text), .select_start = item.text.len, .select_end = item.text.len };
    defer self.allocator.free(expanded.text);
    if (item.isFunction()) {
        // LiteIDE's "func" items: the name and "()", the cursor between
        // the parentheses unless there are no parameters; just the name
        // when a '(' follows already.
        const name_end = std.mem.indexOfScalar(u8, expanded.text, '(') orelse expanded.text.len;
        const has_parameters = Completion.hasParameters(expanded.text, item.detail);
        const next = try editor.byteAt(end);
        const text = if (next == '(')
            try self.allocator.dupe(u8, expanded.text[0..name_end])
        else
            try std.mem.concat(self.allocator, u8, &.{ expanded.text[0..name_end], "()" });
        self.allocator.free(expanded.text);
        const cursor_at = if (next == '(') name_end else if (has_parameters) name_end + 1 else name_end + 2;
        expanded = .{ .text = text, .select_start = cursor_at, .select_end = cursor_at };
    }

    var additional: std.ArrayList(Editor.Replacement) = .empty;
    defer additional.deinit(self.allocator);
    for (item.additional) |edit| {
        try additional.append(self.allocator, .{
            .start = try editor.offsetOfPosition(edit.start.line, edit.start.character, utf16),
            .end = try editor.offsetOfPosition(edit.end.line, edit.end.character, utf16),
            .text = edit.text,
        });
    }
    try editor.applyCompletion(.{ .start = start, .end = end, .text = expanded.text }, expanded.select_start, expanded.select_end, additional.items);
    self.completion.clear();
    self.completion_items_anchor = null;
}

// ---------------------------------------------------------------------------
// Building
// ---------------------------------------------------------------------------

/// Follows LiteIDE's LiteBuild::execBuildAction: the output is cleared
/// first; if a command is running, `run` (BuildAndRun, killold) stops it and
/// starts afterwards, the others refuse.
fn startBuild(self: *App, command: BuildCommand) !void {
    // LiteBuild shows its output window.
    self.bottom = .output;
    if (self.output_options.auto_clear) self.output.clear();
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

fn launch(self: *App, command: BuildCommand) !void {
    // LiteBuild runs in the open file's folder (BUILD_DIR_PATH); without a
    // file there is no build. zig looks for build.zig from there upward.
    const folder = self.editorDir() orelse {
        self.output.print(.err, "Open a file of the project to build it.", .{});
        return;
    };
    try self.selectBuildProject(folder);
    // Build what is on screen, not what was last saved.
    if (self.editor.modified and self.editor.path != null) try self.save();

    var argv: BuildMenu.Argv = .{};
    defer argv.deinit(self.allocator);
    try argv.appendSlice(self.allocator, &.{ "zig", "build" });
    const step: []const u8 = switch (command) {
        .build => "",
        .run => "run",
        .@"test" => "test",
        .step => self.build_step.items,
    };
    if (step.len > 0) try argv.append(self.allocator, step);
    // Debug is zig build's default; asking for it would fail with a
    // build.zig that has no optimize option.
    if (self.build_optimize != .debug) {
        try argv.append(self.allocator, switch (self.build_optimize) {
            inline else => |mode| "-Doptimize=" ++ @tagName(mode),
        });
    }
    try argv.split(self.allocator, self.build_menu.build_args.value());
    // The run arguments go to the program, as TARGETARGS does in LiteIDE's
    // Run action.
    if (std.mem.eql(u8, step, "run")) {
        var program_args: BuildMenu.Argv = .{};
        defer program_args.deinit(self.allocator);
        try program_args.split(self.allocator, self.build_menu.run_args.value());
        if (program_args.list.items.len > 0) {
            try argv.append(self.allocator, "--");
            try argv.appendSlice(self.allocator, program_args.list.items);
        }
    }
    self.build_line.clearRetainingCapacity();
    try self.build_line.print(self.allocator, "{f}", .{argv});

    self.output.print(.command, "$ {s}", .{self.build_line.items});
    const build_dir = try self.allocator.dupe(u8, folder);
    self.runner.start(argv.list.items, build_dir) catch |err| {
        self.allocator.free(build_dir);
        self.output.print(.err, "Could not start zig: {s}", .{@errorName(err)});
        return;
    };
    if (self.build_dir) |old| self.allocator.free(old);
    self.build_dir = build_dir;
    self.build_command = command;
    self.build_started = std.Io.Timestamp.now(self.io, .awake);
    self.output.setInputEnabled(self.runner.stdin != null);
}

fn stopBuild(self: *App) !void {
    self.queued_command = null;
    if (try self.runner.stop()) self.output.print(.warning, "Stopping...", .{});
}

/// LiteIDE's Build menu and Build Configuration, for the open file's
/// folder.
fn showBuildMenu(self: *App) !void {
    const folder = self.editorDir() orelse {
        self.output.print(.err, "Open a file of the project to build it.", .{});
        self.bottom = .output;
        return;
    };
    try self.selectBuildProject(folder);
    try self.build_menu.show(folder);
}

/// Moves finished output from the runner to the output panel. Called on every
/// pass through the main loop.
pub fn pollBuild(self: *App) void {
    self.pollBuildOrFail() catch |err| {
        self.output.print(.err, "Error: {s}", .{@errorName(err)});
    };
    self.pollFileSearch() catch |err| {
        self.output.print(.err, "File search: {s}", .{@errorName(err)});
    };
    self.pollLsp() catch |err| {
        self.output.print(.err, "Language server: {s}", .{@errorName(err)});
    };
    self.build_menu.poll() catch |err| {
        self.output.print(.err, "Build steps: {s}", .{@errorName(err)});
    };
    self.quick_open.poll() catch |err| {
        self.output.print(.err, "Quick Open: {s}", .{@errorName(err)});
    };
    self.pollWatcher() catch |err| {
        self.output.print(.err, "Watching files failed: {s}", .{@errorName(err)});
    };
    self.pollBackup();
    self.afterEvent();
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
    const name = self.build_line.items;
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
    // Compiler paths are relative to the folder zig ran in.
    const root = self.build_dir orelse ".";
    const path = if (std.fs.path.isAbsolute(location.path) or std.mem.eql(u8, root, "."))
        try self.allocator.dupe(u8, location.path)
    else
        try std.fs.path.join(self.allocator, &.{ root, location.path });
    defer self.allocator.free(path);

    try self.openAt(path, location.line - 1, location.column - 1);
}

/// Opens `path` (unless it is the open file) and puts the cursor on `row`
/// at `byte_column`, centered.
fn openAt(self: *App, path: []const u8, row: usize, byte_column: usize) !void {
    if (!try self.openTab(path, true)) return;
    try self.editor.goTo(row, byte_column);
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
pub fn draw(self: *App, screen: vaxis.Window, arena: Allocator) !void {
    screen.hideCursor();
    // Qt's text cursor is a thin line, in the editor and in input fields;
    // the editor asks for a block in overwrite mode. The terminal's own
    // default is often a block, so the shape is always set.
    screen.setCursorShape(.beam);
    if (screen.height < 2) return;

    // The menu bar takes the top row.
    const win = screen.child(.{ .y_off = 1, .height = screen.height - 1 });
    try self.drawBody(win, arena);
    self.updateMenuState();
    try self.menu_bar.draw(screen.child(.{ .height = 1 }), screen.child(.{ .y_off = 1, .height = screen.height -| 2 }), self.theme, arena);
    try self.context_menu.draw(screen.child(.{ .height = screen.height -| 1 }), self.theme, arena);
    // A message box stays over the menus.
    if (self.prompt) |prompt| try self.drawPrompt(win.child(.{ .height = win.height -| 1 }), prompt, arena);
}

fn drawBody(self: *App, win: vaxis.Window, arena: Allocator) !void {
    const status_height: u16 = 1;
    const content_height: u16 = win.height -| status_height;
    const find_height: u16 = if (self.find.visible) self.find.height() + 2 else 0;
    // The sizes the user dragged the borders to, kept within what fits.
    var output_height: u16 = self.bottom_height_setting orelse @min(12, content_height / 3);
    output_height = @min(output_height, content_height -| find_height -| 3);
    const editor_height: u16 = content_height -| output_height -| find_height;
    var tree_width: u16 = 0;
    if (self.tree_visible) {
        tree_width = self.tree_width_setting orelse @min(32, win.width / 4);
        tree_width = @min(tree_width, win.width -| 20);
    }
    const editor_width: u16 = win.width -| tree_width;
    self.layout = .{
        .body = .of(win),
        .tree = if (self.tree_visible) .{ .x = win.x_off, .y = win.y_off, .width = tree_width, .height = content_height } else null,
        .tree_border = if (self.tree_visible and tree_width > 0) win.x_off + tree_width - 1 else null,
        .editor = .{ .x = win.x_off + tree_width, .y = win.y_off, .width = editor_width, .height = editor_height },
        .tabs = .{ .x = win.x_off + tree_width + 1, .y = win.y_off, .width = editor_width -| 2, .height = 1 },
        .find = if (self.find.visible) .{ .x = win.x_off + tree_width, .y = win.y_off + editor_height, .width = editor_width, .height = find_height } else null,
        .bottom = .{ .x = win.x_off + tree_width, .y = win.y_off + editor_height + find_height, .width = editor_width, .height = output_height },
        .bottom_border = win.y_off + editor_height + find_height - 1,
    };

    if (self.tree_visible) {
        const tree_win = self.panel(win, 0, 0, tree_width, content_height, " Folders ", .tree);
        self.tree.icons = self.general_options.file_icons;
        self.tree.draw(tree_win, self.theme, self.focus == .tree);
    }

    const editor_win = self.panel(win, tree_width, 0, editor_width, editor_height, "", .editor);
    try self.drawTabs(win.child(.{ .x_off = tree_width + 1, .y_off = 0, .width = editor_width -| 2, .height = 1 }), arena);
    self.editor.find_marks = if (!self.find.visible) null else if (self.find.finder) |*finder| finder else null;
    try self.editor.draw(editor_win, arena, self.theme, self.focus == .editor);

    if (self.find.visible) {
        const find_title = if (self.find.replace_mode) " Find and Replace " else " Find ";
        const find_win = self.panel(win, tree_width, editor_height, editor_width, find_height, find_title, .find);
        self.find.draw(find_win, self.theme, self.focus == .find);
    }

    if (self.bottom == .search) {
        const search_win = self.panel(win, tree_width, editor_height + find_height, editor_width, output_height, " Search Result (Alt+1 output) ", .output);
        try self.search_panel.draw(search_win, self.theme, self.focus == .output, arena);
    } else {
        const output_title = if (self.runner.running)
            try std.fmt.allocPrint(arena, " Output: {s} (running, F8 stops) ", .{self.build_line.items})
        else
            " Output ";
        const output_win = self.panel(win, tree_width, editor_height + find_height, editor_width, output_height, output_title, .output);
        self.output.draw(output_win, self.theme, self.focus == .output);
    }

    if (self.quick_open.visible) {
        try self.quick_open.draw(win.child(.{ .x_off = tree_width, .y_off = 1, .width = editor_width }), self.theme, arena);
    }
    if (self.completion.visible and self.focus == .editor) {
        if (self.completion_items_anchor) |anchor| {
            if (try self.editor.screenCell(anchor.row, anchor.start)) |cell| {
                // The cell is in screen coordinates.
                try self.completion.draw(win.child(.{ .height = content_height }), cell.x - win.x_off, cell.y + 1 - win.y_off, self.theme, arena);
            }
        }
    }
    if (!self.quick_open.visible and !self.completion.visible) try self.drawSignatureTip(win.child(.{ .height = content_height }), arena);
    // Dialogs and message boxes are centered on the screen.
    const screen = win.child(.{ .height = content_height });
    if (self.build_menu.visible) try self.build_menu.draw(screen, self.theme, arena);
    if (self.options_dialog.visible) try self.options_dialog.draw(screen, self.theme, arena);
    if (self.path_prompt.visible) try self.path_prompt.draw(screen, self.theme, arena);
    if (self.input_dialog.visible) try self.input_dialog.draw(screen, self.theme, arena);

    try self.drawStatusBar(win.child(.{ .y_off = win.height -| 1, .height = 1 }), arena);
}

/// Draws a bordered panel with a title in its top border; returns the inner
/// window.
/// The tab bar on the editor's top border: each file's name, with " *"
/// while it has unsaved changes (EditorManager::modificationChanged).
fn drawTabs(self: *App, row: vaxis.Window, arena: Allocator) !void {
    const labels = try arena.alloc([]const u8, self.editors.items.len);
    for (self.editors.items, labels) |editor, *label| {
        const name = if (editor.path) |path| std.fs.path.basename(path) else editor.displayName();
        label.* = try text_layout.sanitize(arena, try std.fmt.allocPrint(arena, " {s}{s} ", .{ name, if (editor.modified) " *" else "" }));
    }
    // Start early enough to show the tabs before the current one, and late
    // enough for the current one to fit.
    var first = self.current;
    var used: usize = labels[self.current].len;
    while (first > 0 and used + labels[first - 1].len + 1 <= row.width) {
        first -= 1;
        used += labels[first].len + 1;
    }
    const border = if (self.focus == .editor) self.theme.border_focused else self.theme.border;
    self.tab_hits.clear();
    var col: u16 = 0;
    if (first > 0) {
        _ = row.printSegment(.{ .text = "<", .style = border }, .{ .wrap = .none });
        self.tab_hits.add(.{ .x = row.x_off, .y = row.y_off, .width = 1, .height = 1 }, .previous);
        col = 1;
    }
    for (labels[first..], first..) |label, i| {
        if (col + label.len > row.width) {
            if (col < row.width) {
                _ = row.printSegment(.{ .text = ">", .style = border }, .{ .col_offset = row.width - 1, .wrap = .none });
                self.tab_hits.add(.{ .x = row.x_off + row.width - 1, .y = row.y_off, .width = 1, .height = 1 }, .next);
            }
            break;
        }
        var style = if (i == self.current) self.theme.selected else border;
        if (i == self.current) style.bold = true;
        const res = row.printSegment(.{ .text = label, .style = style }, .{ .col_offset = col, .wrap = .none });
        self.tab_hits.add(.{ .x = row.x_off + col, .y = row.y_off, .width = @intCast(label.len), .height = 1 }, .{ .tab = i });
        col = res.col + 1;
    }
}

fn drawPrompt(self: *App, area: vaxis.Window, prompt: Prompt, arena: Allocator) !void {
    var lines: [3][]const u8 = undefined;
    var line_count: usize = 1;
    var buttons: []const u8 = undefined;
    var title: []const u8 = "";
    switch (prompt) {
        .confirm_file => |file_action| {
            switch (file_action) {
                .delete_file => {
                    title = "Delete File";
                    lines[0] = "Are you sure that you want to permanently delete this file?";
                },
                .delete_folder => {
                    title = "Delete Folder";
                    lines[0] = "Are you sure that you want to permanently delete this folder and all of its contents?";
                },
                else => {
                    title = "Move to Trash";
                    lines[0] = "Are you sure that you want move to trash this item?";
                },
            }
            lines[1] = self.prompt_path.items;
            line_count = 2;
            buttons = "[Y]es   [N]o";
        },
        .message => |message_title| {
            title = message_title;
            lines[0] = self.prompt_text.items;
            buttons = "[O]K";
        },
        .paste_conflict => {
            lines[0] = try std.fmt.allocPrint(arena, "An item \"{s}\" already exists in this location.", .{self.prompt_text.items});
            lines[1] = "Do you want to replace it and move old item to trash?";
            line_count = 2;
            buttons = "[S]top   Keep [B]oth   Keep Both [A]ll   [R]eplace   Replace A[l]l";
        },
        .save_changes => |question| {
            lines[0] = try std.fmt.allocPrint(arena, "Save changes to {s}?", .{question.editor.displayName()});
            buttons = "[S]ave   [N]o   [C]ancel";
        },
        .replace => {
            lines[0] = try std.fmt.allocPrint(arena, "{s} already exists.", .{self.path_prompt.path()});
            lines[1] = "Do you want to replace it?";
            line_count = 2;
            buttons = if (self.path_purpose == .new_file) "[Y]es   [N]o   [A]bort" else "[Y]es   [N]o";
        },
        .disk_modified, .disk_deleted => |editor| {
            lines[0] = editor.displayName();
            if (prompt == .disk_modified) {
                lines[1] = "This file has been modified on the drive.";
                lines[2] = "Do you want to reload the file from disk?";
            } else {
                lines[1] = "This file has been deleted from the drive.";
                lines[2] = "Do you want to close the editor?";
            }
            line_count = 3;
            buttons = "[Y]es   Yes to [A]ll   [N]o";
        },
        .about => {
            lines[0] = "zedit";
            lines[1] = "A terminal IDE for Zig and C.";
            lines[2] = "Zig " ++ @import("builtin").zig_version_string ++ ", libvaxis 0.6.0";
            line_count = 3;
            buttons = "[O]K";
        },
    }
    // The buttons, "[X]label" separated by three spaces; each answers as
    // its key does.
    var labels: std.ArrayList([]const u8) = .empty;
    var button_widths: std.ArrayList(u16) = .empty;
    var it = std.mem.splitSequence(u8, buttons, "   ");
    while (it.next()) |label| {
        try labels.append(arena, label);
        try button_widths.append(arena, @intCast(label.len));
    }
    var text_width: usize = buttons.len;
    for (lines[0..line_count]) |*line| {
        line.* = try text_layout.sanitize(arena, line.*);
        text_width = @max(text_width, text_layout.columnOf(line.*, line.len, self.editor_width_method));
    }
    // As wide as the text, up to the screen's width; longer lines wrap
    // and the buttons go on as many rows as they need.
    const width: u16 = @intCast(@min(@as(usize, area.width), text_width + 4));
    if (width < 10 or area.height < 5) return;
    const inner: u16 = width - 4;
    var text_rows: u16 = 0;
    const line_rows = try arena.alloc(u16, line_count);
    for (lines[0..line_count], line_rows) |line, *rows| {
        rows.* = wrap.textRows(area, line, inner);
        text_rows += rows.*;
    }
    const places = try arena.alloc(wrap.Place, labels.items.len);
    const button_rows = wrap.placeButtons(places, button_widths.items, inner, 3, false);
    const height: u16 = @min(area.height, text_rows + button_rows + 2);
    const box = area.child(.{
        .x_off = (area.width - width) / 2,
        .y_off = (area.height - height) / 2,
        .width = width,
        .height = height,
        .border = .{ .where = .all, .style = self.theme.border_focused },
    });
    box.clear();
    if (title.len > 0) {
        const top = area.child(.{ .x_off = (area.width - width) / 2 + 2, .y_off = (area.height - height) / 2, .width = width -| 4, .height = 1 });
        _ = top.printSegment(.{ .text = try std.fmt.allocPrint(arena, " {s} ", .{title}), .style = self.theme.border_focused }, .{ .wrap = .none });
    }
    // The buttons stay at the bottom when the text does not fit.
    const buttons_y = box.height -| button_rows;
    var row: u16 = 0;
    for (lines[0..line_count], line_rows) |line, rows| {
        if (row >= buttons_y) break;
        _ = wrap.printText(box.child(.{ .x_off = 1, .y_off = row, .width = inner, .height = @min(rows, buttons_y - row) }), line, .{});
        row += rows;
    }
    self.prompt_hits.clear();
    for (labels.items, places) |label, place| {
        const y = buttons_y + place.row;
        if (y >= box.height) break;
        _ = box.printSegment(.{ .text = label, .style = .{ .bold = true } }, .{ .row_offset = y, .col_offset = 1 + place.col, .wrap = .none });
        if (std.mem.indexOfScalar(u8, label, '[')) |open| if (open + 1 < label.len) {
            self.prompt_hits.add(.{
                .x = box.x_off + 1 + @as(i32, place.col),
                .y = box.y_off + @as(i32, y),
                .width = @intCast(label.len),
                .height = 1,
            }, std.ascii.toLower(label[open + 1]));
        };
    }
}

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

    const left = try std.fmt.allocPrint(arena, " zedit  Ln {d}, Col {d}  {s}  {s}{s}", .{
        self.editor.row + 1,
        try self.editor.cursorColumn() + 1,
        self.editor.line_ending.name(),
        self.editor.indent.name(),
        // LiteEditor's overwrite label.
        if (self.editor.overwrite) "  [Over]" else "",
    });
    _ = win.printSegment(.{ .text = left, .style = self.theme.status_bar }, .{ .wrap = .none });

    // The mark's message on the cursor line, which LiteIDE shows as the
    // mark's tooltip; it takes the place of the hints.
    if (self.editor.diagnosticAt(self.editor.row)) |diagnostic| {
        const first_line = std.mem.sliceTo(diagnostic.message, '\n');
        const message = try text_layout.sanitize(arena, first_line);
        var style = if (diagnostic.is_error) self.theme.message_error else self.theme.message_warning;
        style.bg = self.theme.status_bar.bg;
        _ = win.printSegment(.{ .text = message, .style = style }, .{ .col_offset = @intCast(@min(left.len + 2, win.width)), .wrap = .none });
        return;
    }

    // The longest hint list that fits, with the keys bound now.
    const Hint = struct { command: Keymap.Command, text: []const u8 };
    const hint_lists = [_][]const Hint{
        &.{ .{ .command = .build, .text = "build" }, .{ .command = .build_and_run, .text = "build+run" }, .{ .command = .@"test", .text = "test" }, .{ .command = .stop_action, .text = "stop" }, .{ .command = .next_error, .text = "next error" }, .{ .command = .find, .text = "find" }, .{ .command = .next_panel, .text = "panel" }, .{ .command = .save, .text = "save" }, .{ .command = .exit, .text = "quit" } },
        &.{ .{ .command = .build, .text = "build" }, .{ .command = .build_and_run, .text = "build+run" }, .{ .command = .@"test", .text = "test" }, .{ .command = .stop_action, .text = "stop" }, .{ .command = .find, .text = "find" }, .{ .command = .next_panel, .text = "panel" }, .{ .command = .exit, .text = "quit" } },
        &.{ .{ .command = .build, .text = "build" }, .{ .command = .next_panel, .text = "panel" }, .{ .command = .exit, .text = "quit" } },
    };
    for (hint_lists) |list| {
        var hints: std.ArrayList(u8) = .empty;
        for (list) |hint| {
            const bindings = self.keymap.bindings.getPtrConst(hint.command).slice();
            if (bindings.len == 0) continue;
            const key = try std.fmt.allocPrint(arena, "{f}", .{bindings[0]});
            // "Ctrl+B" as "^B", as terminals show it.
            const short = if (std.mem.startsWith(u8, key, "Ctrl+")) try std.fmt.allocPrint(arena, "^{s}", .{key[5..]}) else key;
            try hints.print(arena, "{s} {s}  ", .{ short, hint.text });
        }
        const text = std.mem.trimEnd(u8, hints.items, " ");
        if (win.width >= left.len + text.len + 3) {
            _ = win.printSegment(.{ .text = text, .style = self.theme.status_bar }, .{
                .col_offset = @intCast(win.width - text.len - 1),
                .wrap = .none,
            });
            break;
        }
    }
}
