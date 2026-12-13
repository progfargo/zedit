//! The menu bar on the top row, with pull-down menus in the style of the
//! old Turbo C IDE and the menus of LiteIDE's main window. F10 selects the
//! bar, Alt and a title's underlined letter opens that menu.
//!
//! Keys while it is active: Left and Right move between the menus, Up and
//! Down between the items, Enter runs an item or opens a submenu, Escape
//! goes back a level. A letter selects the next item that starts with it.
//! Disabled items are skipped, as QMenu skips them.

const std = @import("std");
const vaxis = @import("vaxis");
const Theme = @import("theme.zig").Theme;
const Key = vaxis.Key;

const MenuBar = @This();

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

    quick_open_file,

    build_configuration,
    stop_action,
    clear_output,
    build,
    build_and_run,
    @"test",

    about,
};

pub const Entry = union(enum) {
    action: Action,
    submenu: Submenu,
    separator,

    pub const Action = struct {
        label: []const u8,
        shortcut: []const u8 = "",
        command: Command,
    };

    pub const Submenu = struct {
        label: []const u8,
        entries: []const Entry,
    };

    fn label(entry: Entry) []const u8 {
        return switch (entry) {
            .action => |action| action.label,
            .submenu => |submenu| submenu.label,
            .separator => "",
        };
    }
};

pub const Menu = struct {
    /// The title with '&' before its mnemonic, as in Qt.
    title: []const u8,
    entries: []const Entry,

    fn mnemonic(menu: Menu) u8 {
        const index = std.mem.indexOfScalar(u8, menu.title, '&').?;
        return std.ascii.toLower(menu.title[index + 1]);
    }
};

fn act(label: []const u8, shortcut: []const u8, command: Command) Entry {
    return .{ .action = .{ .label = label, .shortcut = shortcut, .command = command } };
}

fn sub(label: []const u8, entries: []const Entry) Entry {
    return .{ .submenu = .{ .label = label, .entries = entries } };
}

const sep: Entry = .separator;

/// LiteIDE's menus (ActionManager, LiteApp::createMenus, LiteEditor,
/// LiteFind, QuickOpenManager, LiteBuild) with the items zedit has. The
/// shortcuts are zedit's keys.
pub const menus = [_]Menu{
    .{ .title = "&File", .entries = &.{
        act("New...", "Ctrl+N", .new_file),
        act("Open File...", "Ctrl+O", .open_file),
        act("Open Folder...", "", .open_folder),
        sep,
        act("Save File", "Ctrl+S", .save),
        act("Save File As...", "Ctrl+Shift+S", .save_as),
        act("Save All Files", "", .save_all),
        sep,
        act("Close File", "Ctrl+W", .close_file),
        act("Close All Files", "", .close_all_files),
        act("Close Folder", "", .close_folder),
        act("Close All Folders", "", .close_all_folders),
        sep,
        act("Exit", "Ctrl+Q", .exit),
    } },
    .{ .title = "&Edit", .entries = &.{
        act("Undo", "Ctrl+Z", .undo),
        act("Redo", "Ctrl+Y", .redo),
        sep,
        act("Cut", "Ctrl+X", .cut),
        act("Copy", "Ctrl+C", .copy),
        act("Paste", "Ctrl+V", .paste),
        sep,
        act("Select All", "Ctrl+A", .select_all),
        sep,
        sub("Advanced", &.{
            act("Duplicate", "Ctrl+Shift+D", .duplicate),
            act("Copy Line", "Ctrl+Ins", .copy_line),
            act("Delete Line", "Ctrl+Shift+K", .delete_line),
            act("Cut Line", "Shift+Del", .cut_line),
            act("Move Line Up", "Ctrl+Shift+Up", .move_line_up),
            act("Move Line Down", "Ctrl+Shift+Down", .move_line_down),
            act("Copy Line Up", "Ctrl+Alt+Up", .copy_line_up),
            act("Copy Line Down", "Ctrl+Alt+Down", .copy_line_down),
            act("Join Lines", "Ctrl+J", .join_lines),
            act("Insert Line Before", "Ctrl+Shift+Enter", .insert_line_before),
            act("Insert Line After", "Ctrl+Enter", .insert_line_after),
        }),
        sub("Goto", &.{
            act("Go to Line", "Ctrl+L", .go_to_line),
            act("Go to Matching Brace", "Ctrl+E", .go_to_matching_brace),
        }),
        sep,
        act("Code Complete", "Ctrl+Space", .code_complete),
        sep,
        act("Toggle Comment", "Ctrl+/", .toggle_comment),
    } },
    .{ .title = "F&ind", .entries = &.{
        act("Find", "Ctrl+F", .find),
        act("Find Next", "F3", .find_next),
        act("Find Previous", "Shift+F3", .find_previous),
        sep,
        act("Replace", "Ctrl+H", .replace),
        sep,
        act("File Search", "Ctrl+Shift+F", .file_search),
    } },
    .{ .title = "&View", .entries = &.{
        act("Hide SideBar", "Alt+0", .hide_sidebar),
        sub("Output Windows", &.{
            act("Build Output", "Alt+1", .build_output),
            act("Search Result", "Alt+2", .search_result),
        }),
        sep,
        act("Navigate Backward", "Alt+Left", .navigate_backward),
        act("Navigate Forward", "Alt+Right", .navigate_forward),
    } },
    .{ .title = "&Tools", .entries = &.{
        act("Quick Open File", "Ctrl+P", .quick_open_file),
    } },
    .{ .title = "&Build", .entries = &.{
        act("Build Configuration...", "", .build_configuration),
        sep,
        act("Stop Action", "F8", .stop_action),
        act("Clear Output", "", .clear_output),
        sep,
        act("Build", "Ctrl+B", .build),
        act("Build and Run", "Ctrl+R", .build_and_run),
        act("Test", "Ctrl+T", .@"test"),
    } },
    .{ .title = "&Help", .entries = &.{
        act("About zedit", "", .about),
    } },
};

pub const State = enum {
    closed,
    /// A title is selected and no menu is pulled down.
    bar,
    /// The selected menu is pulled down.
    open,
};

pub const Result = union(enum) {
    none,
    close,
    run: Command,
};

state: State = .closed,
menu: usize = 0,
/// The selected entry of the pulled-down menu.
item: usize = 0,
/// The selected entry of the open submenu, if one is open.
submenu_item: ?usize = null,
/// Set by the owner before each key and draw.
disabled: std.EnumSet(Command) = .empty,
/// Items shown with a check mark; set like `disabled`.
checked: std.EnumSet(Command) = .empty,

pub fn active(self: MenuBar) bool {
    return self.state != .closed;
}

/// F10: selects the first title (Turbo C) without pulling it down.
pub fn activate(self: *MenuBar) void {
    self.state = .bar;
    self.menu = 0;
    self.submenu_item = null;
}

pub fn close(self: *MenuBar) void {
    self.state = .closed;
    self.submenu_item = null;
}

/// The menu whose mnemonic Alt+`key` is, if any.
pub fn menuForAltKey(key: Key) ?usize {
    if (!key.mods.alt or key.mods.ctrl or key.mods.super) return null;
    if (key.codepoint > 0x7f) return null;
    const letter = std.ascii.toLower(@intCast(key.codepoint));
    for (menus, 0..) |menu, i| {
        if (menu.mnemonic() == letter) return i;
    }
    return null;
}

/// Pulls down menu `index`, as Alt and its mnemonic do.
pub fn open(self: *MenuBar, index: usize) void {
    self.menu = index;
    self.state = .open;
    self.submenu_item = null;
    self.item = self.firstSelectable(menus[index].entries, 0, 1) orelse 0;
}

fn selectable(self: MenuBar, entry: Entry) bool {
    return switch (entry) {
        .separator => false,
        .action => |action| !self.disabled.contains(action.command),
        .submenu => |submenu| for (submenu.entries) |child| {
            if (self.selectable(child)) break true;
        } else false,
    };
}

/// The first selectable entry from `start` in direction `step`, wrapping
/// around.
fn firstSelectable(self: MenuBar, entries: []const Entry, start: usize, step: isize) ?usize {
    const count: isize = @intCast(entries.len);
    var i: isize = @intCast(start);
    var n: usize = 0;
    while (n < entries.len) : (n += 1) {
        const index: usize = @intCast(@mod(i, count));
        if (self.selectable(entries[index])) return index;
        i += step;
    }
    return null;
}

fn move(self: MenuBar, entries: []const Entry, current: usize, step: isize) usize {
    const start: isize = @as(isize, @intCast(current)) + step;
    const count: isize = @intCast(entries.len);
    return self.firstSelectable(entries, @intCast(@mod(start, count)), step) orelse current;
}

/// The next selectable entry after `current` whose label starts with
/// `letter`.
fn byLetter(self: MenuBar, entries: []const Entry, current: usize, letter: u8) ?usize {
    var n: usize = 1;
    while (n <= entries.len) : (n += 1) {
        const index = (current + n) % entries.len;
        const entry = entries[index];
        const text = entry.label();
        if (text.len > 0 and std.ascii.toLower(text[0]) == letter and self.selectable(entry)) return index;
    }
    return null;
}

fn switchMenu(self: *MenuBar, step: isize) void {
    const count: isize = menus.len;
    const index: usize = @intCast(@mod(@as(isize, @intCast(self.menu)) + step, count));
    if (self.state == .open) self.open(index) else self.menu = index;
}

pub fn handleKey(self: *MenuBar, key: Key) Result {
    if (key.matches(Key.f10, .{})) {
        self.close();
        return .close;
    }
    if (menuForAltKey(key)) |index| {
        self.open(index);
        return .none;
    }
    switch (self.state) {
        .closed => return .none,
        .bar => return self.barKey(key),
        .open => return if (self.submenu_item != null) self.submenuKey(key) else self.menuKey(key),
    }
}

fn barKey(self: *MenuBar, key: Key) Result {
    if (key.matchesAny(&.{ Key.left, Key.kp_left }, .{})) {
        self.switchMenu(-1);
    } else if (key.matchesAny(&.{ Key.right, Key.kp_right }, .{})) {
        self.switchMenu(1);
    } else if (key.matchesAny(&.{ Key.enter, Key.kp_enter, Key.down, Key.kp_down, Key.up, Key.kp_up }, .{})) {
        self.open(self.menu);
    } else if (key.matches(Key.escape, .{})) {
        self.close();
        return .close;
    } else if (letterOf(key)) |letter| {
        for (menus, 0..) |menu, i| {
            if (menu.mnemonic() == letter) self.open(i);
        }
    }
    return .none;
}

fn menuKey(self: *MenuBar, key: Key) Result {
    const entries = menus[self.menu].entries;
    if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{})) {
        self.item = self.move(entries, self.item, -1);
    } else if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{})) {
        self.item = self.move(entries, self.item, 1);
    } else if (key.matchesAny(&.{ Key.home, Key.kp_home, Key.page_up, Key.kp_page_up }, .{})) {
        self.item = self.firstSelectable(entries, 0, 1) orelse self.item;
    } else if (key.matchesAny(&.{ Key.end, Key.kp_end, Key.page_down, Key.kp_page_down }, .{})) {
        self.item = self.firstSelectable(entries, entries.len - 1, -1) orelse self.item;
    } else if (key.matchesAny(&.{ Key.left, Key.kp_left }, .{})) {
        self.switchMenu(-1);
    } else if (key.matchesAny(&.{ Key.right, Key.kp_right }, .{})) {
        if (entries[self.item] == .submenu) return self.enter(entries[self.item]);
        self.switchMenu(1);
    } else if (key.matchesAny(&.{ Key.enter, Key.kp_enter, Key.space }, .{})) {
        return self.enter(entries[self.item]);
    } else if (key.matches(Key.escape, .{})) {
        self.state = .bar;
    } else if (letterOf(key)) |letter| {
        if (self.byLetter(entries, self.item, letter)) |index| self.item = index;
    }
    return .none;
}

fn submenuKey(self: *MenuBar, key: Key) Result {
    const entries = menus[self.menu].entries[self.item].submenu.entries;
    const current = self.submenu_item.?;
    if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{})) {
        self.submenu_item = self.move(entries, current, -1);
    } else if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{})) {
        self.submenu_item = self.move(entries, current, 1);
    } else if (key.matchesAny(&.{ Key.home, Key.kp_home, Key.page_up, Key.kp_page_up }, .{})) {
        self.submenu_item = self.firstSelectable(entries, 0, 1) orelse current;
    } else if (key.matchesAny(&.{ Key.end, Key.kp_end, Key.page_down, Key.kp_page_down }, .{})) {
        self.submenu_item = self.firstSelectable(entries, entries.len - 1, -1) orelse current;
    } else if (key.matchesAny(&.{ Key.left, Key.kp_left, Key.escape }, .{})) {
        self.submenu_item = null;
    } else if (key.matchesAny(&.{ Key.right, Key.kp_right }, .{})) {
        self.switchMenu(1);
    } else if (key.matchesAny(&.{ Key.enter, Key.kp_enter, Key.space }, .{})) {
        return self.enter(entries[current]);
    } else if (letterOf(key)) |letter| {
        if (self.byLetter(entries, current, letter)) |index| self.submenu_item = index;
    }
    return .none;
}

fn enter(self: *MenuBar, entry: Entry) Result {
    switch (entry) {
        .separator => {},
        .submenu => |submenu| {
            if (self.submenu_item == null) self.submenu_item = self.firstSelectable(submenu.entries, 0, 1);
        },
        .action => |action| {
            if (self.disabled.contains(action.command)) return .none;
            self.close();
            return .{ .run = action.command };
        },
    }
    return .none;
}

fn letterOf(key: Key) ?u8 {
    if (key.mods.ctrl or key.mods.alt or key.mods.super) return null;
    if (key.codepoint > 0x7f or !std.ascii.isAlphanumeric(@intCast(key.codepoint))) return null;
    return std.ascii.toLower(@intCast(key.codepoint));
}

// ---------------------------------------------------------------------------
// Drawing
// ---------------------------------------------------------------------------

/// The column of each title on the bar, after one space of margin.
fn titleColumn(index: usize) u16 {
    var col: u16 = 1;
    for (menus[0..index]) |menu| col += titleWidth(menu) + 2;
    return col;
}

fn titleWidth(menu: Menu) u16 {
    return @intCast(menu.title.len - 1);
}

/// Draws the bar on `bar` (one row) and the pulled-down menus over
/// `screen`.
pub fn draw(self: *MenuBar, bar: vaxis.Window, screen: vaxis.Window, theme: Theme) void {
    bar.fill(.{ .style = theme.menu });
    for (menus, 0..) |menu, i| {
        const selected = self.state != .closed and i == self.menu;
        const style = if (selected) theme.menu_selected else theme.menu;
        const col = titleColumn(i);
        _ = bar.printSegment(.{ .text = " ", .style = style }, .{ .col_offset = col -| 1, .wrap = .none });
        var x = col;
        var rest = menu.title;
        while (rest.len > 0) {
            if (rest[0] == '&' and rest.len > 1) {
                var mnemonic_style = style;
                mnemonic_style.ul_style = .single;
                mnemonic_style.bold = true;
                _ = bar.printSegment(.{ .text = rest[1..2], .style = mnemonic_style }, .{ .col_offset = x, .wrap = .none });
                rest = rest[2..];
            } else {
                _ = bar.printSegment(.{ .text = rest[0..1], .style = style }, .{ .col_offset = x, .wrap = .none });
                rest = rest[1..];
            }
            x += 1;
        }
        _ = bar.printSegment(.{ .text = " ", .style = style }, .{ .col_offset = x, .wrap = .none });
    }
    if (self.state != .open) return;

    const entries = menus[self.menu].entries;
    const box = self.drawBox(screen, entries, @as(i17, titleColumn(self.menu)) - 1, 0, self.item, theme, self.submenu_item == null);
    if (self.submenu_item) |submenu_item| {
        const submenu = entries[self.item].submenu;
        const width = boxWidth(submenu.entries);
        // To the right of the menu, or to its left without room there.
        var x: i17 = box.x + box.width - 1;
        if (x + width > screen.width) x = box.x - width + 1;
        // Its first item level with the item that opened it.
        _ = self.drawBox(screen, submenu.entries, x, box.y + @as(i17, @intCast(self.item)), submenu_item, theme, true);
    }
}

fn boxWidth(entries: []const Entry) u16 {
    var labels: usize = 0;
    var shortcuts: usize = 0;
    for (entries) |entry| {
        switch (entry) {
            .action => |action| {
                labels = @max(labels, vaxis.gwidth.gwidth(action.label, .unicode));
                shortcuts = @max(shortcuts, action.shortcut.len);
            },
            .submenu => |submenu| labels = @max(labels, vaxis.gwidth.gwidth(submenu.label, .unicode) + 2),
            .separator => {},
        }
    }
    // Border, check mark column, label, gap, shortcut, margin, border.
    const gap: usize = if (shortcuts > 0) 3 else 0;
    return @intCast(1 + 2 + labels + gap + shortcuts + 1 + 1);
}

const Box = struct { x: i17, y: i17, width: u16 };

fn drawBox(self: MenuBar, screen: vaxis.Window, entries: []const Entry, x_wanted: i17, y_wanted: i17, selected: usize, theme: Theme, focused: bool) Box {
    const width = boxWidth(entries);
    const height: u16 = @intCast(entries.len + 2);
    var x = x_wanted;
    if (x + width > screen.width) x = @as(i17, screen.width) - width;
    if (x < 0) x = 0;
    var y = y_wanted;
    if (y + height > screen.height) y = @as(i17, screen.height) - height;
    if (y < 0) y = 0;

    const outer = screen.child(.{ .x_off = x, .y_off = y, .width = width, .height = height });
    outer.fill(.{ .style = theme.menu });
    const inner = screen.child(.{
        .x_off = x,
        .y_off = y,
        .width = width,
        .height = height,
        .border = .{ .where = .all, .style = theme.menu },
    });
    for (entries, 0..) |entry, i| {
        const row: u16 = @intCast(i);
        switch (entry) {
            .separator => {
                var col: u16 = 0;
                while (col < width) : (col += 1) {
                    const grapheme = if (col == 0) "├" else if (col == width - 1) "┤" else "─";
                    outer.writeCell(col, row + 1, .{ .char = .{ .grapheme = grapheme, .width = 1 }, .style = theme.menu });
                }
            },
            .action, .submenu => {
                const enabled = self.selectable(entry);
                var style = if (!enabled) theme.menu_disabled else theme.menu;
                if (i == selected and enabled) {
                    style = if (focused) theme.menu_selected else theme.menu_open;
                    inner.child(.{ .y_off = row, .height = 1 }).fill(.{ .style = style });
                }
                if (entry == .action and self.checked.contains(entry.action.command)) {
                    _ = inner.printSegment(.{ .text = "✓", .style = style }, .{ .row_offset = row, .col_offset = 0, .wrap = .none });
                }
                _ = inner.printSegment(.{ .text = entry.label(), .style = style }, .{ .row_offset = row, .col_offset = 2, .wrap = .none });
                const right: []const u8 = switch (entry) {
                    .action => |action| action.shortcut,
                    .submenu => "▸",
                    .separator => unreachable,
                };
                const right_width: u16 = @intCast(vaxis.gwidth.gwidth(right, .unicode));
                _ = inner.printSegment(.{ .text = right, .style = style }, .{
                    .row_offset = row,
                    .col_offset = inner.width -| right_width -| 1,
                    .wrap = .none,
                });
            },
        }
    }
    return .{ .x = x, .y = y, .width = width };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn press(bar: *MenuBar, codepoint: u21, mods: Key.Modifiers) Result {
    return bar.handleKey(.{ .codepoint = codepoint, .mods = mods });
}

test "every menu has a distinct mnemonic" {
    for (menus, 0..) |a, i| {
        for (menus[i + 1 ..]) |b| try testing.expect(a.mnemonic() != b.mnemonic());
    }
}

test "F10, arrows and Enter run an item" {
    var bar: MenuBar = .{};
    bar.activate();
    try testing.expectEqual(State.bar, bar.state);
    _ = press(&bar, Key.right, .{}); // Edit
    _ = press(&bar, Key.enter, .{});
    try testing.expectEqual(State.open, bar.state);
    try testing.expectEqual(0, bar.item); // Undo
    _ = press(&bar, Key.down, .{}); // Redo
    _ = press(&bar, Key.down, .{}); // Cut, past the separator
    try testing.expectEqual(Result{ .run = .cut }, press(&bar, Key.enter, .{}));
    try testing.expectEqual(State.closed, bar.state);
}

test "Escape goes back one level" {
    var bar: MenuBar = .{};
    bar.open(1);
    _ = press(&bar, 'a', .{}); // Advanced
    _ = press(&bar, Key.right, .{});
    try testing.expectEqual(0, bar.submenu_item);
    _ = press(&bar, Key.escape, .{});
    try testing.expectEqual(null, bar.submenu_item);
    try testing.expectEqual(State.open, bar.state);
    _ = press(&bar, Key.escape, .{});
    try testing.expectEqual(State.bar, bar.state);
    try testing.expectEqual(Result.close, press(&bar, Key.escape, .{}));
    try testing.expectEqual(State.closed, bar.state);
}

test "submenu items run and Right moves to the next menu" {
    var bar: MenuBar = .{};
    try testing.expectEqual(3, menuForAltKey(.{ .codepoint = 'v', .mods = .{ .alt = true } }));
    bar.open(1);
    _ = press(&bar, 'g', .{}); // Goto
    _ = press(&bar, Key.enter, .{});
    _ = press(&bar, Key.up, .{}); // wraps to Go to Matching Brace
    try testing.expectEqual(Result{ .run = .go_to_matching_brace }, press(&bar, Key.enter, .{}));

    bar.open(1);
    _ = press(&bar, 'g', .{});
    _ = press(&bar, Key.right, .{});
    _ = press(&bar, Key.right, .{});
    try testing.expectEqual(2, bar.menu);
    try testing.expectEqual(null, bar.submenu_item);
}

test "disabled items are skipped and do not run" {
    var bar: MenuBar = .{};
    bar.disabled.insert(.stop_action);
    bar.open(5); // Build
    _ = press(&bar, Key.down, .{});
    try testing.expectEqual(Command.clear_output, menus[5].entries[bar.item].action.command);
    bar.disabled.insert(.build_configuration);
    bar.open(5);
    try testing.expectEqual(Command.clear_output, menus[5].entries[bar.item].action.command);
}
