//! The options set in View > Options and what zedit remembers between
//! sessions (find options, build arguments). zedit writes them to
//! `$XDG_CONFIG_HOME/zedit/settings.json` (else `~/.config/zedit/...`) as
//! LiteIDE writes its QSettings file; nobody has to edit it.

const std = @import("std");
const Keymap = @import("Keymap.zig");
const Allocator = std.mem.Allocator;

/// LiteEditor's options; the defaults are LiteIDE's.
pub const EditorOptions = struct {
    auto_indent: bool = true,
    auto_braces: AutoBraces = .{},
    line_numbers: bool = true,
    completion_fuzzy: bool = true,
    completion_case_sensitive: bool = false,
    completion_prefix_length: u8 = 1,

    pub const default: EditorOptions = .{};
};

/// One switch per pair (LiteEditor's autoBraces0..4).
pub const AutoBraces = struct {
    brace: bool = true,
    paren: bool = true,
    bracket: bool = true,
    single_quote: bool = true,
    double_quote: bool = true,

    pub fn allows(braces: AutoBraces, opening: u8) bool {
        return switch (opening) {
            '{' => braces.brace,
            '(' => braces.paren,
            '[' => braces.bracket,
            '\'' => braces.single_quote,
            '"' => braces.double_quote,
            else => false,
        };
    }
};

pub const General = struct {
    /// LiteApp's "Auto reload or close editor buffer, if underlying file is
    /// modified/deleted": files without unsaved changes are reloaded or
    /// closed without asking.
    auto_reload: bool = false,
    /// Nerd Font icons before the folder view's names; off by default, as
    /// zedit cannot tell whether the terminal's font has them.
    file_icons: bool = false,
};

pub const Output = struct {
    /// LiteBuild's output "Auto Clear".
    auto_clear: bool = true,
};

/// The Gopls options page, for every language server.
pub const LanguageServers = struct {
    /// "Show diagnostics from gopls": off by default, as in LiteIDE.
    show_diagnostics: bool = false,
};

pub const Find = struct {
    match_word: bool = true,
    match_case: bool = true,
    regex: bool = false,
    wrap_around: bool = true,
};

pub const FileSearch = struct {
    match_word: bool = false,
    match_case: bool = false,
    regex: bool = false,
    sub_dirs: bool = true,
    auto_switch: bool = true,
};

/// The build and run arguments of one project, by the folder of its
/// `build.zig` (LiteBuild keeps them by build path).
pub const BuildArgs = struct {
    folder: []const u8,
    build_args: []const u8 = "",
    run_args: []const u8 = "",
    /// Build > Optimize; debug passes no option, so a `build.zig` without
    /// `standardOptimizeOption` still builds.
    optimize: std.builtin.Optimize = .debug,
};

/// The file's contents.
pub const Stored = struct {
    editor: EditorOptions = .{},
    general: General = .{},
    output: Output = .{},
    language_servers: LanguageServers = .{},
    /// The color scheme's id (Options > Color Style).
    color_scheme: []const u8 = "terminal",
    find: Find = .{},
    file_search: FileSearch = .{},
    build: []const BuildArgs = &.{},
    /// Commands whose keys differ from the defaults, as "Ctrl+B; F7".
    keys: std.json.ArrayHashMap([]const u8) = .{},
};

/// `$XDG_CONFIG_HOME/zedit/settings.json`, else under `$HOME/.config`;
/// null without either.
pub fn path(allocator: Allocator, xdg_config_home: ?[]const u8, home: ?[]const u8) !?[]u8 {
    if (xdg_config_home) |dir| if (std.fs.path.isAbsolute(dir)) {
        return try std.fs.path.join(allocator, &.{ dir, "zedit", "settings.json" });
    };
    const home_dir = home orelse return null;
    if (home_dir.len == 0) return null;
    return try std.fs.path.join(allocator, &.{ home_dir, ".config", "zedit", "settings.json" });
}

/// Reads the file; null if it does not exist.
pub fn load(allocator: Allocator, io: std.Io, file_path: []const u8) !?std.json.Parsed(Stored) {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(4 << 20)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    defer allocator.free(bytes);
    return try std.json.parseFromSlice(Stored, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

/// Writes the file atomically, creating its folder.
pub fn save(allocator: Allocator, io: std.Io, file_path: []const u8, stored: Stored) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(stored, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');

    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(file_path)) |dir| try cwd.createDirPath(io, dir);
    var atomic_file = try cwd.createFileAtomic(io, file_path, .{ .replace = true });
    defer atomic_file.deinit(io);
    try atomic_file.file.writeStreamingAll(io, out.written());
    try atomic_file.file.sync(io);
    try atomic_file.replace(io);
}

/// Applies the stored keys over the defaults. Commands with keys that do
/// not parse keep their defaults; their names go to `invalid`.
pub fn applyKeys(keymap: *Keymap, keys: std.json.ArrayHashMap([]const u8), invalid: ?*std.ArrayList(u8), allocator: Allocator) !void {
    keymap.* = .default;
    var it = keys.map.iterator();
    while (it.next()) |entry| {
        const command = std.meta.stringToEnum(Keymap.Command, entry.key_ptr.*) orelse continue;
        const bindings = Keymap.parseBindings(entry.value_ptr.*) catch {
            if (invalid) |list| {
                if (list.items.len > 0) try list.appendSlice(allocator, ", ");
                try list.appendSlice(allocator, entry.key_ptr.*);
            }
            continue;
        };
        keymap.bindings.set(command, bindings);
    }
}

/// The keys that differ from the defaults, formatted in `arena`.
pub fn changedKeys(arena: Allocator, keymap: *const Keymap) !std.json.ArrayHashMap([]const u8) {
    var keys: std.json.ArrayHashMap([]const u8) = .{};
    for (std.enums.values(Keymap.Command)) |command| {
        const bindings = keymap.bindings.get(command);
        if (bindings.eql(Keymap.defaultBindings(command))) continue;
        try keys.map.put(arena, @tagName(command), try std.fmt.allocPrint(arena, "{f}", .{bindings}));
    }
    return keys;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "settings survive a save and a load" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const file_path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/config/zedit/settings.json", .{tmp.sub_path});
    try testing.expectEqual(null, try load(testing.allocator, io, file_path));

    var keymap: Keymap = .default;
    keymap.bindings.set(.duplicate, try Keymap.parseBindings("Ctrl+D"));
    var stored: Stored = .{
        .editor = .{ .auto_indent = false, .completion_prefix_length = 3 },
        .find = .{ .regex = true },
        .build = &.{.{ .folder = "/p", .build_args = "-Dcpu=baseline", .run_args = "\"a b\"", .optimize = .fast }},
        .keys = try changedKeys(arena, &keymap),
    };
    stored.editor.auto_braces.paren = false;
    try save(testing.allocator, io, file_path, stored);

    const parsed = (try load(testing.allocator, io, file_path)).?;
    defer parsed.deinit();
    const value = parsed.value;
    try testing.expect(!value.editor.auto_indent);
    try testing.expect(!value.editor.auto_braces.paren);
    try testing.expect(value.editor.auto_braces.brace);
    try testing.expectEqual(3, value.editor.completion_prefix_length);
    try testing.expect(value.find.regex);
    try testing.expectEqualStrings("\"a b\"", value.build[0].run_args);
    try testing.expectEqual(std.builtin.Optimize.fast, value.build[0].optimize);

    var loaded: Keymap = .default;
    try applyKeys(&loaded, value.keys, null, testing.allocator);
    try testing.expect(loaded.bindings.get(.duplicate).eql(try Keymap.parseBindings("Ctrl+D")));
    try testing.expect(loaded.bindings.get(.build).eql(Keymap.defaultBindings(.build)));
    try testing.expectEqual(1, value.keys.map.count());
}

test "unknown fields are ignored and bad keys keep their defaults" {
    const parsed = try std.json.parseFromSlice(Stored, testing.allocator,
        \\{"editor": {"line_numbers": false, "future": 1}, "keys": {"build": "Hyper+B", "nothing": "F1"}}
    , .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    defer parsed.deinit();
    try testing.expect(!parsed.value.editor.line_numbers);
    var keymap: Keymap = .default;
    var invalid: std.ArrayList(u8) = .empty;
    defer invalid.deinit(testing.allocator);
    try applyKeys(&keymap, parsed.value.keys, &invalid, testing.allocator);
    try testing.expectEqualStrings("build", invalid.items);
    try testing.expect(keymap.bindings.get(.build).eql(Keymap.defaultBindings(.build)));
}

test "settings path" {
    const a = (try path(testing.allocator, "/x", "/home/u")).?;
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("/x/zedit/settings.json", a);
    const b = (try path(testing.allocator, "relative", "/home/u")).?;
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("/home/u/.config/zedit/settings.json", b);
    try testing.expectEqual(null, try path(testing.allocator, null, null));
}
