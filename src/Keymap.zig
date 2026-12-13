//! The commands keys can be bound to, their default keys, and the user's
//! bindings. Keys are written as in LiteIDE's Keyboard options, Qt's
//! portable text: "Ctrl+Shift+S", several separated by ';' ("Ctrl+B; F7").

const std = @import("std");
const vaxis = @import("vaxis");
const Key = vaxis.Key;
const Allocator = std.mem.Allocator;

const Keymap = @This();

pub const Command = enum {
    new_file,
    open_file,
    open_folder,
    save,
    save_as,
    save_all,
    close_file,
    close_all_files,
    close_folder,
    close_all_folders,
    exit,

    undo,
    redo,
    cut,
    copy,
    paste,
    select_all,
    duplicate,
    copy_line,
    delete_line,
    cut_line,
    move_line_up,
    move_line_down,
    copy_line_up,
    copy_line_down,
    join_lines,
    insert_line_before,
    insert_line_after,
    go_to_line,
    go_to_matching_brace,
    code_complete,
    toggle_comment,
    go_to_definition,

    find,
    find_next,
    find_previous,
    replace,
    file_search,

    hide_sidebar,
    build_output,
    search_result,
    navigate_backward,
    navigate_forward,
    next_tab,
    previous_tab,
    next_panel,
    options,

    quick_open_file,
    quick_open_symbol,

    build_configuration,
    optimize_debug,
    optimize_release_safe,
    optimize_release_fast,
    optimize_release_small,
    stop_action,
    clear_output,
    build,
    build_and_run,
    @"test",
    next_error,
    previous_error,

    backup_options,
    take_backup,

    about,

    /// The optimize mode a command picks, for the Build > Optimize items.
    pub fn optimizeMode(command: Command) ?std.builtin.Optimize {
        return switch (command) {
            .optimize_debug => .debug,
            .optimize_release_safe => .safe,
            .optimize_release_fast => .fast,
            .optimize_release_small => .small,
            else => null,
        };
    }

    /// Where a command's keys work: everywhere, or in the editor (other
    /// panels keep the key for themselves).
    pub fn scope(command: Command) Scope {
        return switch (command) {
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
            .code_complete,
            .toggle_comment,
            => .editor,
            else => .global,
        };
    }

    /// The command's name as its menu item shows it.
    pub fn label(command: Command) []const u8 {
        return switch (command) {
            .new_file => "New...",
            .open_file => "Open File...",
            .open_folder => "Open Folder...",
            .save => "Save File",
            .save_as => "Save File As...",
            .save_all => "Save All Files",
            .close_file => "Close File",
            .close_all_files => "Close All Files",
            .close_folder => "Close Folder",
            .close_all_folders => "Close All Folders",
            .exit => "Exit",
            .undo => "Undo",
            .redo => "Redo",
            .cut => "Cut",
            .copy => "Copy",
            .paste => "Paste",
            .select_all => "Select All",
            .duplicate => "Duplicate",
            .copy_line => "Copy Line",
            .delete_line => "Delete Line",
            .cut_line => "Cut Line",
            .move_line_up => "Move Line Up",
            .move_line_down => "Move Line Down",
            .copy_line_up => "Copy Line Up",
            .copy_line_down => "Copy Line Down",
            .join_lines => "Join Lines",
            .insert_line_before => "Insert Line Before",
            .insert_line_after => "Insert Line After",
            .go_to_line => "Go to Line",
            .go_to_matching_brace => "Go to Matching Brace",
            .code_complete => "Code Complete",
            .toggle_comment => "Toggle Comment",
            .go_to_definition => "Go to Definition",
            .find => "Find",
            .find_next => "Find Next",
            .find_previous => "Find Previous",
            .replace => "Replace",
            .file_search => "File Search",
            .hide_sidebar => "Hide SideBar",
            .build_output => "Build Output",
            .search_result => "Search Result",
            .navigate_backward => "Navigate Backward",
            .navigate_forward => "Navigate Forward",
            .next_tab => "Go to next tab",
            .previous_tab => "Go to previous tab",
            .next_panel => "Next Panel",
            .options => "Options...",
            .quick_open_file => "Quick Open File",
            .quick_open_symbol => "Quick Open Symbol",
            .build_configuration => "Build Configuration...",
            .optimize_debug => "Debug",
            .optimize_release_safe => "Release Safe",
            .optimize_release_fast => "Release Fast",
            .optimize_release_small => "Release Small",
            .stop_action => "Stop Action",
            .clear_output => "Clear Output",
            .build => "Build",
            .build_and_run => "Build and Run",
            .@"test" => "Test",
            .next_error => "Next Error",
            .previous_error => "Previous Error",
            .backup_options => "Backup Options...",
            .take_backup => "Take Backup",
            .about => "About zedit",
        };
    }

    /// The default keys: LiteIDE's where it has them, else zedit's.
    pub fn defaultKeys(command: Command) []const u8 {
        return switch (command) {
            .new_file => "Ctrl+N",
            .open_file => "Ctrl+O",
            .save => "Ctrl+S",
            .save_as => "Ctrl+Shift+S",
            .close_file => "Ctrl+W",
            .exit => "Ctrl+Q",
            .undo => "Ctrl+Z",
            .redo => "Ctrl+Y; Ctrl+Shift+Z",
            .cut => "Ctrl+X",
            .copy => "Ctrl+C",
            .paste => "Ctrl+V; Shift+Ins",
            .select_all => "Ctrl+A",
            .duplicate => "Ctrl+Shift+D",
            .copy_line => "Ctrl+Ins",
            .delete_line => "Ctrl+Shift+K",
            .cut_line => "Shift+Del",
            .move_line_up => "Ctrl+Shift+Up",
            .move_line_down => "Ctrl+Shift+Down",
            .copy_line_up => "Ctrl+Alt+Up",
            .copy_line_down => "Ctrl+Alt+Down",
            .join_lines => "Ctrl+J",
            .insert_line_before => "Ctrl+Shift+Return",
            .insert_line_after => "Ctrl+Return",
            .go_to_line => "Ctrl+L",
            .go_to_matching_brace => "Ctrl+E",
            .code_complete => "Ctrl+Space",
            .toggle_comment => "Ctrl+/",
            // GolangEdit's Jump to Declaration.
            .go_to_definition => "Ctrl+Shift+J; F2",
            .find => "Ctrl+F",
            .find_next => "F3; Ctrl+G",
            .find_previous => "Shift+F3; Ctrl+Shift+G",
            .replace => "Ctrl+H",
            .file_search => "Ctrl+Shift+F",
            .hide_sidebar => "Alt+0",
            .build_output => "Alt+1",
            .search_result => "Alt+2",
            .navigate_backward => "Alt+Left",
            .navigate_forward => "Alt+Right",
            .next_tab => "Ctrl+Tab; Alt+.",
            .previous_tab => "Ctrl+Shift+Tab; Alt+,",
            .next_panel => "F6",
            .quick_open_file => "Ctrl+P",
            .quick_open_symbol => "Ctrl+Shift+O",
            .stop_action => "F8",
            .build => "Ctrl+B; F7",
            .build_and_run => "Ctrl+R; Ctrl+F7",
            .@"test" => "Ctrl+T",
            .next_error => "F4",
            .previous_error => "Shift+F4",
            .open_folder,
            .save_all,
            .close_all_files,
            .close_folder,
            .close_all_folders,
            .options,
            .build_configuration,
            .optimize_debug,
            .optimize_release_safe,
            .optimize_release_fast,
            .optimize_release_small,
            .clear_output,
            .backup_options,
            .take_backup,
            .about,
            => "",
        };
    }
};

pub const Scope = enum { global, editor };

pub const Mods = packed struct(u4) {
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    meta: bool = false,
};

pub const Binding = struct {
    codepoint: u21,
    mods: Mods,

    /// Whether `key` is this binding, counting the keypad's keys and the
    /// codes legacy terminals send for Ctrl+/ (0x1f) and Ctrl+Space
    /// (Ctrl+@) as the same keys.
    pub fn matches(binding: Binding, key: Key) bool {
        const mods: Key.Modifiers = .{ .ctrl = binding.mods.ctrl, .alt = binding.mods.alt, .shift = binding.mods.shift, .super = binding.mods.meta };
        if (key.matches(binding.codepoint, mods)) return true;
        if (keypadTwin(binding.codepoint)) |twin| if (key.matches(twin, mods)) return true;
        const only_ctrl = eqlMods(binding.mods, .{ .ctrl = true });
        if (only_ctrl and binding.codepoint == '/' and key.codepoint == 0x1f and key.mods.eql(.{})) return true;
        if (only_ctrl and binding.codepoint == Key.space and key.matches('@', .{ .ctrl = true })) return true;
        return false;
    }

    pub fn eql(a: Binding, b: Binding) bool {
        return a.codepoint == b.codepoint and eqlMods(a.mods, b.mods);
    }

    /// Writes the binding as Qt's portable text: "Ctrl+Alt+Shift+Meta+X".
    pub fn format(binding: Binding, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (binding.mods.ctrl) try writer.writeAll("Ctrl+");
        if (binding.mods.alt) try writer.writeAll("Alt+");
        if (binding.mods.shift) try writer.writeAll("Shift+");
        if (binding.mods.meta) try writer.writeAll("Meta+");
        for (key_names) |entry| {
            if (entry.codepoint == binding.codepoint) return writer.writeAll(entry.name);
        }
        if (binding.codepoint >= 'a' and binding.codepoint <= 'z') {
            return writer.writeByte(std.ascii.toUpper(@intCast(binding.codepoint)));
        }
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(binding.codepoint, &buffer) catch return writer.writeAll("?");
        try writer.writeAll(buffer[0..len]);
    }
};

fn eqlMods(a: Mods, b: Mods) bool {
    return @as(u4, @bitCast(a)) == @as(u4, @bitCast(b));
}

fn keypadTwin(codepoint: u21) ?u21 {
    return switch (codepoint) {
        Key.enter => Key.kp_enter,
        Key.up => Key.kp_up,
        Key.down => Key.kp_down,
        Key.left => Key.kp_left,
        Key.right => Key.kp_right,
        Key.home => Key.kp_home,
        Key.end => Key.kp_end,
        Key.page_up => Key.kp_page_up,
        Key.page_down => Key.kp_page_down,
        Key.insert => Key.kp_insert,
        Key.delete => Key.kp_delete,
        else => null,
    };
}

const KeyName = struct { name: []const u8, codepoint: u21 };

/// Qt's names first; the others are read too.
const key_names = [_]KeyName{
    .{ .name = "Return", .codepoint = Key.enter },
    .{ .name = "Tab", .codepoint = Key.tab },
    .{ .name = "Backspace", .codepoint = Key.backspace },
    .{ .name = "Esc", .codepoint = Key.escape },
    .{ .name = "Space", .codepoint = Key.space },
    .{ .name = "Ins", .codepoint = Key.insert },
    .{ .name = "Del", .codepoint = Key.delete },
    .{ .name = "Home", .codepoint = Key.home },
    .{ .name = "End", .codepoint = Key.end },
    .{ .name = "PgUp", .codepoint = Key.page_up },
    .{ .name = "PgDown", .codepoint = Key.page_down },
    .{ .name = "Left", .codepoint = Key.left },
    .{ .name = "Right", .codepoint = Key.right },
    .{ .name = "Up", .codepoint = Key.up },
    .{ .name = "Down", .codepoint = Key.down },
    .{ .name = "F1", .codepoint = Key.f1 },
    .{ .name = "F2", .codepoint = Key.f2 },
    .{ .name = "F3", .codepoint = Key.f3 },
    .{ .name = "F4", .codepoint = Key.f4 },
    .{ .name = "F5", .codepoint = Key.f5 },
    .{ .name = "F6", .codepoint = Key.f6 },
    .{ .name = "F7", .codepoint = Key.f7 },
    .{ .name = "F8", .codepoint = Key.f8 },
    .{ .name = "F9", .codepoint = Key.f9 },
    .{ .name = "F10", .codepoint = Key.f10 },
    .{ .name = "F11", .codepoint = Key.f11 },
    .{ .name = "F12", .codepoint = Key.f12 },
    .{ .name = "Enter", .codepoint = Key.enter },
    .{ .name = "Escape", .codepoint = Key.escape },
    .{ .name = "Insert", .codepoint = Key.insert },
    .{ .name = "Delete", .codepoint = Key.delete },
    .{ .name = "PageUp", .codepoint = Key.page_up },
    .{ .name = "PageDown", .codepoint = Key.page_down },
};

pub const ParseError = error{InvalidKey};

/// Reads one key such as "Ctrl+Shift+S"; names and modifiers ignore case.
pub fn parseBinding(text: []const u8) ParseError!Binding {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return error.InvalidKey;
    var mods: Mods = .{};
    var rest = trimmed;
    while (true) {
        // A '+' at the end is the key itself ("Ctrl++").
        const plus = std.mem.indexOfScalarPos(u8, rest, 1, '+') orelse break;
        const name = rest[0..plus];
        if (std.ascii.eqlIgnoreCase(name, "ctrl") or std.ascii.eqlIgnoreCase(name, "control")) {
            mods.ctrl = true;
        } else if (std.ascii.eqlIgnoreCase(name, "alt")) {
            mods.alt = true;
        } else if (std.ascii.eqlIgnoreCase(name, "shift")) {
            mods.shift = true;
        } else if (std.ascii.eqlIgnoreCase(name, "meta") or std.ascii.eqlIgnoreCase(name, "super")) {
            mods.meta = true;
        } else {
            return error.InvalidKey;
        }
        rest = rest[plus + 1 ..];
    }
    for (key_names) |entry| {
        if (std.ascii.eqlIgnoreCase(rest, entry.name)) return .{ .codepoint = entry.codepoint, .mods = mods };
    }
    const view = std.unicode.Utf8View.init(rest) catch return error.InvalidKey;
    var it = view.iterator();
    const codepoint = it.nextCodepoint() orelse return error.InvalidKey;
    if (it.nextCodepoint() != null) return error.InvalidKey;
    if (codepoint < 0x21 or codepoint == 0x7f) return error.InvalidKey;
    // Letters are stored lowercase, as terminals report them.
    const stored: u21 = if (codepoint < 0x80) std.ascii.toLower(@intCast(codepoint)) else codepoint;
    return .{ .codepoint = stored, .mods = mods };
}

pub const max_bindings = 4;

pub const Bindings = struct {
    items: [max_bindings]Binding = undefined,
    len: u8 = 0,

    pub fn slice(bindings: *const Bindings) []const Binding {
        return bindings.items[0..bindings.len];
    }

    pub fn eql(a: Bindings, b: Bindings) bool {
        if (a.len != b.len) return false;
        for (a.items[0..a.len], b.items[0..b.len]) |x, y| {
            if (!x.eql(y)) return false;
        }
        return true;
    }

    pub fn format(bindings: Bindings, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (bindings.items[0..bindings.len], 0..) |binding, i| {
            if (i > 0) try writer.writeAll("; ");
            try binding.format(writer);
        }
    }
};

/// Reads "Ctrl+B; F7"; an empty text means no keys.
pub fn parseBindings(text: []const u8) (ParseError || error{TooManyKeys})!Bindings {
    var result: Bindings = .{};
    var parts = std.mem.splitScalar(u8, text, ';');
    while (parts.next()) |part| {
        if (std.mem.trim(u8, part, " \t").len == 0) continue;
        const binding = try parseBinding(part);
        var duplicate = false;
        for (result.slice()) |existing| duplicate = duplicate or existing.eql(binding);
        if (duplicate) continue;
        if (result.len == max_bindings) return error.TooManyKeys;
        result.items[result.len] = binding;
        result.len += 1;
    }
    return result;
}

pub fn defaultBindings(command: Command) Bindings {
    return parseBindings(command.defaultKeys()) catch unreachable;
}

bindings: std.EnumArray(Command, Bindings),

pub fn initDefault() Keymap {
    var keymap: Keymap = .{ .bindings = .initUndefined() };
    for (std.enums.values(Command)) |command| keymap.bindings.set(command, defaultBindings(command));
    return keymap;
}

pub const default: Keymap = blk: {
    @setEvalBranchQuota(100000);
    break :blk initDefault();
};

/// The command `key` is bound to in `scope`.
pub fn lookup(keymap: *const Keymap, key: Key, scope: Scope) ?Command {
    for (std.enums.values(Command)) |command| {
        if (command.scope() != scope) continue;
        for (keymap.bindings.getPtrConst(command).slice()) |binding| {
            if (binding.matches(key)) return command;
        }
    }
    return null;
}

/// Another command that has one of `bindings`, if any. Global keys work
/// in the editor too, so any two commands conflict.
pub fn conflict(keymap: *const Keymap, command: Command, bindings: Bindings) ?Command {
    for (std.enums.values(Command)) |other| {
        if (other == command) continue;
        for (keymap.bindings.getPtrConst(other).slice()) |a| {
            for (bindings.slice()) |b| {
                if (a.eql(b)) return other;
            }
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectFormat(expected: []const u8, bindings: Bindings) !void {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try bindings.format(&writer);
    try testing.expectEqualStrings(expected, writer.buffered());
}

test "keys are read and written as Qt's portable text" {
    try expectFormat("Ctrl+Shift+S", try parseBindings("ctrl+shift+s"));
    try expectFormat("Ctrl+B; F7", try parseBindings(" Ctrl+B ;F7; "));
    try expectFormat("Ctrl+Alt+Up; Shift+Del", try parseBindings("Control+Alt+Up; Shift+Delete"));
    try expectFormat("Ctrl++", try parseBindings("Ctrl++"));
    try expectFormat("Alt+.", try parseBindings("Alt+."));
    try expectFormat("", try parseBindings(""));
    try expectFormat("F3", try parseBindings("F3; f3"));
    try testing.expectError(error.InvalidKey, parseBindings("Ctrl+"));
    try testing.expectError(error.InvalidKey, parseBindings("Hyper+X"));
    try testing.expectError(error.InvalidKey, parseBindings("Ctrl+AB"));
    try testing.expectError(error.TooManyKeys, parseBindings("A; B; C; D; E"));
}

test "every default parses" {
    for (std.enums.values(Command)) |command| _ = try parseBindings(command.defaultKeys());
}

test "defaults do not conflict" {
    const keymap = default;
    for (std.enums.values(Command)) |command| {
        try testing.expectEqual(null, keymap.conflict(command, keymap.bindings.get(command)));
    }
}

test "lookup by scope, keypad and legacy codes" {
    const keymap = default;
    try testing.expectEqual(Command.build, keymap.lookup(.{ .codepoint = Key.f7 }, .global));
    try testing.expectEqual(Command.save_as, keymap.lookup(.{ .codepoint = 's', .mods = .{ .ctrl = true, .shift = true } }, .global));
    try testing.expectEqual(null, keymap.lookup(.{ .codepoint = 'z', .mods = .{ .ctrl = true } }, .global));
    try testing.expectEqual(Command.undo, keymap.lookup(.{ .codepoint = 'z', .mods = .{ .ctrl = true } }, .editor));
    try testing.expectEqual(Command.insert_line_after, keymap.lookup(.{ .codepoint = Key.kp_enter, .mods = .{ .ctrl = true } }, .editor));
    try testing.expectEqual(Command.toggle_comment, keymap.lookup(.{ .codepoint = 0x1f }, .editor));
    try testing.expectEqual(Command.code_complete, keymap.lookup(.{ .codepoint = '@', .mods = .{ .ctrl = true } }, .editor));
}
