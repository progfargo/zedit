//! A context menu (QMenu::popup): a box of items at the mouse pointer,
//! with at most one level of submenus. It opens with no item selected.
//!
//! Keys: Up and Down move between the items (skipping separators and
//! disabled items), Home and End go to the first and last, Enter or Space
//! runs an item or opens a submenu, Right opens a submenu and Left closes
//! it, Escape closes a submenu or the menu, and a letter selects the next
//! item that starts with it.
//!
//! The mouse: moving over an item selects it and opens its submenu,
//! releasing a button on an item runs it, and a press outside the menu
//! closes it without going anywhere else.

const std = @import("std");
const vaxis = @import("vaxis");
const Theme = @import("theme.zig").Theme;
const Keymap = @import("Keymap.zig");
const mouse = @import("mouse.zig");
const menu_box = @import("menu_box.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const ContextMenu = @This();

/// The folder view's actions (BaseFolderView and MultiFolderView).
pub const FileAction = enum {
    open_folder,
    open_file,
    new_file,
    new_folder,
    rename_file,
    rename_folder,
    move_to_trash,
    delete_file,
    delete_folder,
    copy,
    paste,
    copy_path,
    reload_folder,
    close_folder,

    pub fn label(action: FileAction) []const u8 {
        return switch (action) {
            .open_folder => "Open Folder...",
            .open_file => "Open File",
            .new_file => "New File...",
            .new_folder => "New Folder...",
            .rename_file => "Rename File...",
            .rename_folder => "Rename Folder...",
            .move_to_trash => "Move To Trash",
            .delete_file => "Delete File",
            .delete_folder => "Delete Folder",
            .copy => "Copy",
            .paste => "Paste",
            .copy_path => "Copy Path",
            .reload_folder => "Reload Folder",
            .close_folder => "Close Folder",
        };
    }
};

/// The editor tab bar's actions (EditorManager's tab context menu).
pub const TabAction = enum {
    close,
    close_others,
    close_left,
    close_right,
    close_all,
    close_same_folder,
    close_other_folders,
    copy_path,

    pub fn label(action: TabAction) []const u8 {
        return switch (action) {
            .close => "Close",
            .close_others => "Close Others",
            .close_left => "Close Left Tabs",
            .close_right => "Close Right Tabs",
            .close_all => "Close All",
            .close_same_folder => "Close Files in Same Folder",
            .close_other_folders => "Close Files in Other Folders",
            .copy_path => "Copy Full Path to Clipboard",
        };
    }
};

pub const Id = union(enum) {
    command: Keymap.Command,
    file: FileAction,
    tab: TabAction,
};

pub const Item = union(enum) {
    action: Action,
    submenu: Submenu,
    separator,

    pub const Action = struct {
        label: []const u8,
        id: Id,
        shortcut: []const u8 = "",
        enabled: bool = true,
    };

    pub const Submenu = struct {
        label: []const u8,
        items: []const Item,
    };

    fn label(item: Item) []const u8 {
        return switch (item) {
            .action => |action| action.label,
            .submenu => |submenu| submenu.label,
            .separator => "",
        };
    }

    fn selectable(item: Item) bool {
        return switch (item) {
            .action => |action| action.enabled,
            .submenu => |submenu| for (submenu.items) |child| {
                if (child.selectable()) break true;
            } else false,
            .separator => false,
        };
    }
};

pub const Result = union(enum) {
    none,
    close,
    run: Id,
};

allocator: Allocator,
/// Holds the items and their text while the menu is shown.
arena: std.heap.ArenaAllocator,
visible: bool = false,
items: []const Item = &.{},
/// Where it was asked for, in screen cells.
x: i32 = 0,
y: i32 = 0,
item: ?usize = null,
/// The selected item of the open submenu; null while none is open.
submenu_item: ?usize = null,
menu_rect: mouse.Rect = .{},
submenu_rect: ?mouse.Rect = null,

pub fn init(allocator: Allocator) ContextMenu {
    return .{ .allocator = allocator, .arena = .init(allocator) };
}

pub fn deinit(self: *ContextMenu) void {
    self.arena.deinit();
}

/// Starts a new menu; build its items with `itemsAllocator` and pass them
/// to `show`.
pub fn begin(self: *ContextMenu) Allocator {
    self.visible = false;
    self.items = &.{};
    _ = self.arena.reset(.retain_capacity);
    return self.arena.allocator();
}

/// Shows `items` (allocated with the allocator `begin` returned) at the
/// screen cell (`x`, `y`).
pub fn show(self: *ContextMenu, items: []const Item, x: i32, y: i32) void {
    self.items = items;
    self.x = x;
    self.y = y;
    self.item = null;
    self.submenu_item = null;
    self.visible = items.len > 0;
}

pub fn hide(self: *ContextMenu) void {
    self.visible = false;
    self.submenu_item = null;
}

/// The first selectable item from `start` in direction `step`, wrapping
/// around.
fn firstSelectable(items: []const Item, start: usize, step: isize) ?usize {
    const count: isize = @intCast(items.len);
    var i: isize = @intCast(start);
    var n: usize = 0;
    while (n < items.len) : (n += 1) {
        const index: usize = @intCast(@mod(i, count));
        if (items[index].selectable()) return index;
        i += step;
    }
    return null;
}

fn move(items: []const Item, current: ?usize, step: isize) ?usize {
    const start: isize = if (current) |c| @as(isize, @intCast(c)) + step else if (step > 0) 0 else -1;
    const count: isize = @intCast(items.len);
    return firstSelectable(items, @intCast(@mod(start, count)), step) orelse current;
}

fn byLetter(items: []const Item, current: ?usize, letter: u8) ?usize {
    var n: usize = 1;
    while (n <= items.len) : (n += 1) {
        const index = if (current) |c| (c + n) % items.len else n - 1;
        const item = items[index];
        const text = item.label();
        if (text.len > 0 and std.ascii.toLower(text[0]) == letter and item.selectable()) return index;
    }
    return null;
}

fn letterOf(key: Key) ?u8 {
    if (key.mods.ctrl or key.mods.alt or key.mods.super) return null;
    if (key.codepoint > 0x7f or !std.ascii.isAlphanumeric(@intCast(key.codepoint))) return null;
    return std.ascii.toLower(@intCast(key.codepoint));
}

fn openSubmenu(self: *ContextMenu) void {
    const index = self.item orelse return;
    if (self.items[index] != .submenu) return;
    self.submenu_item = firstSelectable(self.items[index].submenu.items, 0, 1);
}

fn enter(self: *ContextMenu, item: Item) Result {
    switch (item) {
        .separator => {},
        .submenu => if (self.submenu_item == null) self.openSubmenu(),
        .action => |action| {
            if (!action.enabled) return .none;
            self.hide();
            return .{ .run = action.id };
        },
    }
    return .none;
}

pub fn handleKey(self: *ContextMenu, key: Key) Result {
    if (self.submenu_item) |current| {
        const items = self.items[self.item.?].submenu.items;
        if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{})) {
            self.submenu_item = move(items, current, -1);
        } else if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{})) {
            self.submenu_item = move(items, current, 1);
        } else if (key.matchesAny(&.{ Key.home, Key.kp_home, Key.page_up, Key.kp_page_up }, .{})) {
            self.submenu_item = firstSelectable(items, 0, 1) orelse current;
        } else if (key.matchesAny(&.{ Key.end, Key.kp_end, Key.page_down, Key.kp_page_down }, .{})) {
            self.submenu_item = firstSelectable(items, items.len - 1, -1) orelse current;
        } else if (key.matchesAny(&.{ Key.left, Key.kp_left, Key.escape }, .{})) {
            self.submenu_item = null;
        } else if (key.matchesAny(&.{ Key.enter, Key.kp_enter, Key.space }, .{})) {
            return self.enter(items[current]);
        } else if (letterOf(key)) |letter| {
            if (byLetter(items, current, letter)) |index| self.submenu_item = index;
        }
        return .none;
    }
    if (key.matches(Key.escape, .{})) {
        self.hide();
        return .close;
    }
    if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{})) {
        self.item = move(self.items, self.item, -1);
    } else if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{})) {
        self.item = move(self.items, self.item, 1);
    } else if (key.matchesAny(&.{ Key.home, Key.kp_home, Key.page_up, Key.kp_page_up }, .{})) {
        self.item = firstSelectable(self.items, 0, 1) orelse self.item;
    } else if (key.matchesAny(&.{ Key.end, Key.kp_end, Key.page_down, Key.kp_page_down }, .{})) {
        self.item = firstSelectable(self.items, self.items.len - 1, -1) orelse self.item;
    } else if (key.matchesAny(&.{ Key.right, Key.kp_right }, .{})) {
        self.openSubmenu();
    } else if (key.matchesAny(&.{ Key.enter, Key.kp_enter, Key.space }, .{})) {
        if (self.item) |index| return self.enter(self.items[index]);
    } else if (letterOf(key)) |letter| {
        if (byLetter(self.items, self.item, letter)) |index| self.item = index;
    }
    return .none;
}

/// Takes every event while the menu is shown.
pub fn handleMouse(self: *ContextMenu, e: mouse.Event) Result {
    if (e.isWheel()) return .none;
    if (self.submenu_rect) |rect| if (menu_box.rowAt(rect, e)) |row| {
        const items = self.items[self.item.?].submenu.items;
        if (row < items.len) {
            if (items[row].selectable()) self.submenu_item = row;
            if (e.kind == .release and e.button != .none) return self.enter(items[row]);
        }
        return .none;
    };
    if (menu_box.rowAt(self.menu_rect, e)) |row| {
        if (row < self.items.len and self.items[row].selectable()) {
            if (self.item != row or self.submenu_item == null) {
                self.item = row;
                self.submenu_item = null;
                if (self.items[row] == .submenu) self.openSubmenu();
            }
            if (e.kind == .release and e.button != .none and self.items[row] == .action) return self.enter(self.items[row]);
        }
        return .none;
    }
    if (e.in(self.menu_rect)) return .none;
    if (self.submenu_rect) |rect| if (e.in(rect)) return .none;
    if (e.kind == .press) {
        self.hide();
        return .close;
    }
    return .none;
}

fn boxRows(arena: Allocator, items: []const Item) ![]menu_box.Row {
    const rows = try arena.alloc(menu_box.Row, items.len);
    for (items, rows) |item, *row| {
        row.* = switch (item) {
            .separator => .{ .separator = true },
            .action => |action| .{ .label = action.label, .right = action.shortcut, .enabled = action.enabled },
            .submenu => |submenu| .{ .label = submenu.label, .right = "▸", .enabled = item.selectable() },
        };
    }
    return rows;
}

/// Draws the menu over `screen`, which covers the terminal.
pub fn draw(self: *ContextMenu, screen: vaxis.Window, theme: Theme, arena: Allocator) !void {
    if (!self.visible) return;
    const rows = try boxRows(arena, self.items);
    const width: i32 = menu_box.width(rows);
    const height: i32 = @intCast(rows.len + 2);
    // QMenu::popup: below and to the right of the point, flipped to the
    // other side where it does not fit.
    var x = self.x - screen.x_off;
    var y = self.y - screen.y_off;
    if (x + width > screen.width and x - width + 1 >= 0) x = x - width + 1;
    if (y + height > screen.height and y - height + 1 >= 0) y = y - height + 1;
    self.menu_rect = menu_box.draw(screen, rows, x, y, self.item, self.submenu_item == null, theme);
    self.submenu_rect = null;
    if (self.submenu_item) |submenu_item| {
        const items = self.items[self.item.?].submenu.items;
        const sub_rows = try boxRows(arena, items);
        const sub_width = menu_box.width(sub_rows);
        const box_x = self.menu_rect.x - screen.x_off;
        var sub_x: i32 = box_x + self.menu_rect.width - 1;
        if (sub_x + sub_width > screen.width) sub_x = box_x - sub_width + 1;
        const sub_y = self.menu_rect.y - screen.y_off + @as(i32, @intCast(self.item.?));
        self.submenu_rect = menu_box.draw(screen, sub_rows, sub_x, sub_y, submenu_item, true, theme);
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "keys move past separators and disabled items and run an item" {
    var menu: ContextMenu = .init(testing.allocator);
    defer menu.deinit();
    const a = menu.begin();
    const sub = try a.dupe(Item, &.{
        .{ .action = .{ .label = "Duplicate", .id = .{ .command = .duplicate } } },
        .{ .action = .{ .label = "Join Lines", .id = .{ .command = .join_lines } } },
    });
    const items = try a.dupe(Item, &.{
        .{ .action = .{ .label = "Cut", .id = .{ .command = .cut }, .enabled = false } },
        .{ .action = .{ .label = "Copy", .id = .{ .command = .copy } } },
        .separator,
        .{ .submenu = .{ .label = "Advanced", .items = sub } },
    });
    menu.show(items, 5, 5);
    try testing.expectEqual(null, menu.item);
    _ = menu.handleKey(.{ .codepoint = Key.down });
    try testing.expectEqual(1, menu.item);
    _ = menu.handleKey(.{ .codepoint = Key.down });
    try testing.expectEqual(3, menu.item);
    _ = menu.handleKey(.{ .codepoint = Key.right });
    try testing.expectEqual(0, menu.submenu_item);
    _ = menu.handleKey(.{ .codepoint = 'j' });
    try testing.expectEqual(Result{ .run = .{ .command = .join_lines } }, menu.handleKey(.{ .codepoint = Key.enter }));
    try testing.expect(!menu.visible);
}

test "the mouse selects, runs and closes" {
    var menu: ContextMenu = .init(testing.allocator);
    defer menu.deinit();
    const a = menu.begin();
    const items = try a.dupe(Item, &.{
        .{ .action = .{ .label = "Rename File...", .id = .{ .file = .rename_file } } },
        .{ .action = .{ .label = "Delete File", .id = .{ .file = .delete_file } } },
    });
    menu.show(items, 0, 0);
    // As drawn at the top left corner: the items are on rows 1 and 2.
    menu.menu_rect = .{ .x = 0, .y = 0, .width = 20, .height = 4 };
    _ = menu.handleMouse(.{ .col = 3, .row = 2, .button = .none, .kind = .motion });
    try testing.expectEqual(1, menu.item);
    try testing.expectEqual(Result{ .run = .{ .file = .delete_file } }, menu.handleMouse(.{ .col = 3, .row = 2, .button = .left, .kind = .release }));
    menu.show(items, 0, 0);
    try testing.expectEqual(Result.close, menu.handleMouse(.{ .col = 30, .row = 2, .button = .left, .kind = .press }));
    try testing.expect(!menu.visible);
}
