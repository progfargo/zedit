//! The menu bar on the top row, with pull-down menus in the style of the
//! old Turbo C IDE and the menus of LiteIDE's main window. F10 selects the
//! bar, Alt and a title's underlined letter opens that menu.
//!
//! Keys while it is active: Left and Right move between the menus, Up and
//! Down between the items, Enter runs an item or opens a submenu, Escape
//! goes back a level. A letter selects the next item that starts with it.
//! Disabled items are skipped, as QMenu skips them.
//!
//! The mouse works as on QMenuBar: a click on a title pulls its menu down
//! or up, moving over the titles switches menus while one is down, moving
//! over the items selects them and opens submenus, and releasing the
//! button on an item runs it. A click anywhere else closes the menus.

const std = @import("std");
const vaxis = @import("vaxis");
const Theme = @import("theme.zig").Theme;
const Keymap = @import("Keymap.zig");
const mouse = @import("mouse.zig");
const menu_box = @import("menu_box.zig");
const Key = vaxis.Key;

const MenuBar = @This();

pub const Command = Keymap.Command;

pub const Entry = union(enum) {
    action: Action,
    submenu: Submenu,
    separator,

    pub const Action = struct {
        command: Command,
    };

    pub const Submenu = struct {
        label: []const u8,
        entries: []const Entry,
    };

    fn label(entry: Entry) []const u8 {
        return switch (entry) {
            .action => |action| action.command.label(),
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

fn act(command: Command) Entry {
    return .{ .action = .{ .command = command } };
}

fn sub(label: []const u8, entries: []const Entry) Entry {
    return .{ .submenu = .{ .label = label, .entries = entries } };
}

const sep: Entry = .separator;

/// LiteIDE's menus (ActionManager, LiteApp::createMenus, LiteEditor,
/// LiteFind, QuickOpenManager, LiteBuild) with the items zedit has. Each
/// item shows the first key bound to its command.
pub const menus = [_]Menu{
    .{ .title = "&File", .entries = &.{
        act(.new_file),
        act(.open_file),
        act(.open_folder),
        sep,
        act(.save),
        act(.save_as),
        act(.save_all),
        sep,
        act(.close_file),
        act(.close_all_files),
        act(.close_folder),
        act(.close_all_folders),
        sep,
        act(.exit),
    } },
    .{ .title = "&Edit", .entries = &.{
        act(.undo),
        act(.redo),
        sep,
        act(.cut),
        act(.copy),
        act(.paste),
        sep,
        act(.select_all),
        sep,
        sub("Advanced", &.{
            act(.duplicate),
            act(.copy_line),
            act(.delete_line),
            act(.cut_line),
            act(.move_line_up),
            act(.move_line_down),
            act(.copy_line_up),
            act(.copy_line_down),
            act(.join_lines),
            act(.insert_line_before),
            act(.insert_line_after),
        }),
        sub("Goto", &.{
            act(.go_to_line),
            act(.go_to_matching_brace),
        }),
        sep,
        act(.code_complete),
        sep,
        act(.toggle_comment),
        sep,
        act(.go_to_definition),
    } },
    .{ .title = "F&ind", .entries = &.{
        act(.find),
        act(.find_next),
        act(.find_previous),
        sep,
        act(.replace),
        sep,
        act(.file_search),
    } },
    .{ .title = "&View", .entries = &.{
        act(.hide_sidebar),
        sub("Output Windows", &.{
            act(.build_output),
            act(.search_result),
        }),
        sep,
        act(.navigate_backward),
        act(.navigate_forward),
        sep,
        act(.options),
    } },
    .{ .title = "&Tools", .entries = &.{
        act(.quick_open_file),
        act(.quick_open_symbol),
    } },
    .{ .title = "&Build", .entries = &.{
        act(.build_configuration),
        sub("Optimize", &.{
            act(.optimize_debug),
            act(.optimize_release_safe),
            act(.optimize_release_fast),
            act(.optimize_release_small),
        }),
        sep,
        act(.stop_action),
        act(.clear_output),
        sep,
        act(.build),
        act(.build_and_run),
        act(.@"test"),
    } },
    .{ .title = "Bac&kup", .entries = &.{
        act(.backup_options),
        act(.take_backup),
    } },
    .{ .title = "&Help", .entries = &.{
        act(.about),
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
keymap: *const Keymap = &Keymap.default,
/// Where the bar and the boxes were drawn last.
bar_rect: mouse.Rect = .{},
menu_rect: ?mouse.Rect = null,
submenu_rect: ?mouse.Rect = null,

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
        // Closing the last open menu leaves the menu bar too.
        self.close();
        return .close;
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
pub fn draw(self: *MenuBar, bar: vaxis.Window, screen: vaxis.Window, theme: Theme, arena: std.mem.Allocator) !void {
    self.bar_rect = .of(bar);
    self.menu_rect = null;
    self.submenu_rect = null;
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
    const rows = try self.boxRows(entries, arena);
    const box = menu_box.draw(screen, rows, @as(i32, titleColumn(self.menu)) - 1, 0, self.item, self.submenu_item == null, theme);
    self.menu_rect = box;
    if (self.submenu_item) |submenu_item| {
        const submenu = entries[self.item].submenu;
        const sub_rows = try self.boxRows(submenu.entries, arena);
        const width = menu_box.width(sub_rows);
        // To the right of the menu, or to its left without room there.
        const box_x = box.x - screen.x_off;
        var x: i32 = box_x + box.width - 1;
        if (x + width > screen.width) x = box_x - width + 1;
        // Its first item level with the item that opened it.
        self.submenu_rect = menu_box.draw(screen, sub_rows, x, box.y - screen.y_off + @as(i32, @intCast(self.item)), submenu_item, true, theme);
    }
}

/// The first key of the command, as the menu shows it.
fn shortcut(self: MenuBar, command: Command, arena: std.mem.Allocator) ![]const u8 {
    const bindings = self.keymap.bindings.getPtrConst(command).slice();
    if (bindings.len == 0) return "";
    return std.fmt.allocPrint(arena, "{f}", .{bindings[0]});
}

fn boxRows(self: MenuBar, entries: []const Entry, arena: std.mem.Allocator) ![]menu_box.Row {
    const rows = try arena.alloc(menu_box.Row, entries.len);
    for (entries, rows) |entry, *row| {
        row.* = switch (entry) {
            .separator => .{ .separator = true },
            .action => |action| .{
                .label = action.command.label(),
                .right = try self.shortcut(action.command, arena),
                .enabled = self.selectable(entry),
                .checked = self.checked.contains(action.command),
            },
            .submenu => |submenu| .{ .label = submenu.label, .right = "▸", .enabled = self.selectable(entry) },
        };
    }
    return rows;
}

// ---------------------------------------------------------------------------
// Mouse
// ---------------------------------------------------------------------------

/// The title under the event on the bar.
fn titleAt(self: MenuBar, e: mouse.Event) ?usize {
    if (!e.in(self.bar_rect)) return null;
    const x = e.x(self.bar_rect);
    for (menus, 0..) |menu, i| {
        const col: i32 = titleColumn(i);
        if (x >= col - 1 and x <= col + titleWidth(menu)) return i;
    }
    return null;
}

/// Handles the event if it is the bar's: any event while a menu is active,
/// else a press on the bar. Null if it is not.
pub fn handleMouse(self: *MenuBar, e: mouse.Event) ?Result {
    if (!self.active()) {
        if (e.isPress(.left) and e.in(self.bar_rect)) {
            if (self.titleAt(e)) |index| self.open(index);
            return .none;
        }
        return null;
    }
    if (e.isWheel()) return .none;
    if (self.titleAt(e)) |index| {
        switch (e.kind) {
            // QMenuBar: a click on the open menu's title closes it.
            .press => if (e.button == .left) {
                if (self.state == .open and index == self.menu) {
                    self.close();
                    return .close;
                }
                self.open(index);
            },
            .motion, .drag => if (self.state == .open and index != self.menu) self.open(index),
            .release => {},
        }
        return .none;
    }
    if (self.state == .open) {
        const entries = menus[self.menu].entries;
        if (self.submenu_rect) |rect| if (menu_box.rowAt(rect, e)) |row| {
            const sub_entries = entries[self.item].submenu.entries;
            if (row < sub_entries.len) {
                if (self.selectable(sub_entries[row])) self.submenu_item = row;
                if (e.kind == .release and e.button == .left) return self.enter(sub_entries[row]);
            }
            return .none;
        };
        if (self.menu_rect) |rect| if (menu_box.rowAt(rect, e)) |row| {
            if (row < entries.len and self.selectable(entries[row])) {
                if (row != self.item or self.submenu_item == null) {
                    self.item = row;
                    self.submenu_item = null;
                    // QMenu opens a submenu under the pointer.
                    if (entries[row] == .submenu) _ = self.enter(entries[row]);
                }
                if (e.kind == .release and e.button == .left and entries[row] == .action) return self.enter(entries[row]);
            }
            return .none;
        };
        if (self.menu_rect) |rect| if (e.in(rect)) return .none;
        if (self.submenu_rect) |rect| if (e.in(rect)) return .none;
    }
    // A press outside closes the menus and goes nowhere else, as a Qt
    // popup takes it.
    if (e.kind == .press) {
        self.close();
        return .close;
    }
    return .none;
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
    try testing.expectEqual(Result.close, press(&bar, Key.escape, .{}));
    try testing.expect(!bar.active());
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
    _ = press(&bar, Key.down, .{}); // Optimize
    _ = press(&bar, Key.down, .{});
    try testing.expectEqual(Command.clear_output, menus[5].entries[bar.item].action.command);
    bar.disabled.insert(.build_configuration);
    // A submenu whose items are all disabled is skipped too.
    inline for (.{ .optimize_debug, .optimize_release_safe, .optimize_release_fast, .optimize_release_small }) |command| bar.disabled.insert(command);
    bar.open(5);
    try testing.expectEqual(Command.clear_output, menus[5].entries[bar.item].action.command);
}
