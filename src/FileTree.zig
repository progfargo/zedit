//! The folder view (LiteIDE's MultiFolderWindow): the folders the user
//! opened, each a top-level row, starting with none. Directories are read
//! when first expanded. `rows` is the flattened list of visible nodes,
//! rebuilt when a directory opens or closes or a folder is added or closed.
//!
//! `rows` points into `roots` and the `children` lists of loaded
//! directories. Those change only in `refresh`, `addFolder` and
//! `closeFolder`, which rebuild `rows` afterwards.
//!
//! The mouse works as on a QTreeView: a click selects a row, a click on a
//! folder's arrow opens or closes it, a double click opens a file
//! (MultiFolderWindow::doubleClickedFolderView) or a folder, the wheel
//! scrolls, and a right click selects the row and asks for its context
//! menu.

const std = @import("std");
const vaxis = @import("vaxis");
const Theme = @import("theme.zig").Theme;
const text_layout = @import("text_layout.zig");
const mouse = @import("mouse.zig");
const file_icons = @import("file_icons.zig");
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const FileTree = @This();

allocator: Allocator,
/// The open folders, in the order they were added; each allocated on its
/// own so `rows` can point at it.
roots: std.ArrayList(*Node) = .empty,
rows: std.ArrayList(*Node) = .empty,
selected: usize = 0,
scroll: usize = 0,
/// Rows per page for Page Up/Down; updated on every draw.
page_size: usize = 1,
/// False after the wheel scrolled the selection out of view; the next
/// change of the selection brings it back.
follow_selection: bool = true,
/// Where the rows were drawn last.
rect: mouse.Rect = .{},
/// Whether names get a Nerd Font icon.
icons: bool = false,

pub const Node = struct {
    name: []u8,
    /// `name` made safe to print (control characters and invalid UTF-8 escaped).
    label: []u8,
    /// The folder as it was opened, joined with the names below it, e.g.
    /// "src/main.zig" in the folder ".".
    path: []u8,
    kind: Kind,
    /// An open folder has depth 0, its children 1.
    depth: usize,
    expanded: bool = false,
    loaded: bool = false,
    children: std.ArrayList(Node) = .empty,

    pub const Kind = enum { file, directory };

    fn deinit(node: *Node, allocator: Allocator) void {
        for (node.children.items) |*child| child.deinit(allocator);
        node.children.deinit(allocator);
        allocator.free(node.name);
        allocator.free(node.label);
        allocator.free(node.path);
    }

    /// Directories first, then by name ignoring case.
    fn lessThan(_: void, a: Node, b: Node) bool {
        if (a.kind != b.kind) return a.kind == .directory;
        return std.ascii.lessThanIgnoreCase(a.name, b.name);
    }
};

pub const Action = union(enum) {
    none,
    /// Owned by the tree.
    open_file: []const u8,
    /// A right click: on a row (selected now), or on no row.
    context_menu: ?*Node,
};

pub fn init(allocator: Allocator) FileTree {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *FileTree) void {
    for (self.roots.items) |root| {
        root.deinit(self.allocator);
        self.allocator.destroy(root);
    }
    self.roots.deinit(self.allocator);
    self.rows.deinit(self.allocator);
    self.* = undefined;
}

pub const AddError = error{ NotADirectory, AlreadyOpen } || Allocator.Error || std.Io.Dir.OpenError || std.Io.Dir.Iterator.Error ||
    std.Io.Dir.StatFileError || std.Io.Dir.RealPathFileAllocError;

/// Adds a folder, expanded and selected (MultiFolderWindow::addFolderList).
/// A folder that is open already is not added again.
pub fn addFolder(self: *FileTree, io: std.Io, folder: []const u8) AddError!void {
    const stat = try std.Io.Dir.cwd().statFile(io, folder, .{});
    if (stat.kind != .directory) return error.NotADirectory;
    const real = try std.Io.Dir.cwd().realPathFileAlloc(io, folder, self.allocator);
    defer self.allocator.free(real);
    for (self.roots.items) |root| {
        const other = std.Io.Dir.cwd().realPathFileAlloc(io, root.path, self.allocator) catch continue;
        defer self.allocator.free(other);
        if (std.mem.eql(u8, other, real)) return error.AlreadyOpen;
    }

    // Without trailing separators, except for the root directory.
    var path_end = folder.len;
    while (path_end > 1 and std.fs.path.isSep(folder[path_end - 1])) path_end -= 1;
    const display = std.fs.path.basename(real);
    const name = try self.allocator.dupe(u8, if (display.len == 0) real else display);
    errdefer self.allocator.free(name);
    const label = try text_layout.sanitize(self.allocator, name);
    errdefer self.allocator.free(label);
    const path = try self.allocator.dupe(u8, folder[0..path_end]);
    errdefer self.allocator.free(path);

    const node = try self.allocator.create(Node);
    errdefer self.allocator.destroy(node);
    node.* = .{ .name = name, .label = label, .path = path, .kind = .directory, .depth = 0, .expanded = true };
    errdefer node.deinit(self.allocator);
    try self.loadChildren(io, node);
    try self.roots.append(self.allocator, node);
    try self.rebuildRows();
    for (self.rows.items, 0..) |row, i| {
        if (row == node) self.selected = i;
    }
}

/// The open folder the selected row belongs to.
pub fn selectedFolder(self: *FileTree) ?usize {
    if (self.rows.items.len == 0) return null;
    var i = self.selected + 1;
    while (i > 0) {
        i -= 1;
        const node = self.rows.items[i];
        if (node.depth == 0) {
            for (self.roots.items, 0..) |root, index| {
                if (root == node) return index;
            }
        }
    }
    return null;
}

pub fn closeFolder(self: *FileTree, index: usize) Allocator.Error!void {
    const root = self.roots.orderedRemove(index);
    self.rows.clearRetainingCapacity();
    root.deinit(self.allocator);
    self.allocator.destroy(root);
    try self.rebuildRows();
}

pub fn closeAllFolders(self: *FileTree) void {
    self.rows.clearRetainingCapacity();
    for (self.roots.items) |root| {
        root.deinit(self.allocator);
        self.allocator.destroy(root);
    }
    self.roots.clearRetainingCapacity();
    self.selected = 0;
    self.scroll = 0;
}

/// The paths of the open folders, as they were opened.
pub fn folderPaths(self: *FileTree, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    for (self.roots.items) |root| try out.append(self.allocator, root.path);
}

fn loadChildren(self: *FileTree, io: std.Io, node: *Node) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, node.path, .{ .iterate = true });
    defer dir.close(io);

    var children: std.ArrayList(Node) = .empty;
    errdefer {
        for (children.items) |*child| child.deinit(self.allocator);
        children.deinit(self.allocator);
    }

    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        const kind: Node.Kind = switch (entry.kind) {
            .directory => .directory,
            // A link to a directory is shown as a directory. Broken links
            // are files; opening one reports the error.
            .sym_link => blk: {
                const target = dir.statFile(io, entry.name, .{}) catch break :blk .file;
                break :blk if (target.kind == .directory) .directory else .file;
            },
            else => .file,
        };

        const name = try self.allocator.dupe(u8, entry.name);
        errdefer self.allocator.free(name);
        const label = try text_layout.sanitize(self.allocator, entry.name);
        errdefer self.allocator.free(label);
        const path = try joinPath(self.allocator, node.path, entry.name);
        errdefer self.allocator.free(path);

        try children.append(self.allocator, .{
            .name = name,
            .label = label,
            .path = path,
            .kind = kind,
            .depth = node.depth + 1,
        });
    }

    std.mem.sort(Node, children.items, {}, Node.lessThan);
    node.children = children;
    node.loaded = true;
}

/// Children of "." get plain relative paths ("src", not "./src").
fn joinPath(allocator: Allocator, folder: []const u8, name: []const u8) ![]u8 {
    if (std.mem.eql(u8, folder, ".")) return allocator.dupe(u8, name);
    return std.fs.path.join(allocator, &.{ folder, name });
}

fn rebuildRows(self: *FileTree) Allocator.Error!void {
    self.rows.clearRetainingCapacity();
    for (self.roots.items) |root| {
        try self.rows.append(self.allocator, root);
        if (root.expanded) try self.addVisibleChildren(root);
    }
    if (self.selected >= self.rows.items.len) self.selected = self.rows.items.len -| 1;
}

fn addVisibleChildren(self: *FileTree, node: *Node) Allocator.Error!void {
    for (node.children.items) |*child| {
        try self.rows.append(self.allocator, child);
        if (child.expanded) try self.addVisibleChildren(child);
    }
}

/// Whether `node` is one of the open folders.
pub fn isRoot(self: FileTree, node: *const Node) bool {
    for (self.roots.items) |root| {
        if (root == node) return true;
    }
    return false;
}

/// The open folder with the path `path`, as it was opened.
pub fn rootIndex(self: FileTree, path: []const u8) ?usize {
    for (self.roots.items, 0..) |root, i| {
        if (std.mem.eql(u8, root.path, path)) return i;
    }
    return null;
}

/// The row under the event, if any.
fn rowAt(self: FileTree, e: mouse.Event) ?usize {
    if (!e.in(self.rect)) return null;
    const index = self.scroll + @as(usize, @intCast(e.y(self.rect)));
    return if (index < self.rows.items.len) index else null;
}

pub fn handleMouse(self: *FileTree, io: std.Io, e: mouse.Event) !Action {
    if (e.isWheel()) {
        const lines = e.wheelLines();
        if (lines == 0) return .none;
        const max_scroll = self.rows.items.len -| self.page_size;
        const target = @as(isize, @intCast(self.scroll)) + lines;
        self.scroll = @min(max_scroll, @as(usize, @intCast(@max(0, target))));
        self.follow_selection = false;
        return .none;
    }
    switch (e.kind) {
        .press => {},
        // Dragging moves the current row, as in a single-selection view.
        .drag => {
            if (e.button == .left) if (self.rowAt(e)) |index| self.select(index);
            return .none;
        },
        .release, .motion => return .none,
    }
    const index = self.rowAt(e) orelse {
        return if (e.button == .right) .{ .context_menu = null } else .none;
    };
    const node = self.rows.items[index];
    switch (e.button) {
        .left => {
            self.select(index);
            const marker_col: i32 = @intCast(@min(node.depth * 2, self.rect.width));
            const on_marker = node.kind == .directory and e.x(self.rect) >= marker_col and e.x(self.rect) < marker_col + 2;
            // QTreeView: the press on the arrow opens or closes the
            // directory, and a double click there does nothing more.
            if (on_marker) {
                if (e.clicks != 2) try self.setExpanded(io, node, !node.expanded);
            } else if (e.clicks == 2) {
                switch (node.kind) {
                    .file => return .{ .open_file = node.path },
                    .directory => try self.setExpanded(io, node, !node.expanded),
                }
            }
        },
        .right => {
            self.select(index);
            return .{ .context_menu = node };
        },
        else => {},
    }
    return .none;
}

fn select(self: *FileTree, index: usize) void {
    self.selected = index;
    self.follow_selection = true;
}

pub fn handleKey(self: *FileTree, io: std.Io, key: Key) !Action {
    if (self.rows.items.len == 0) return .none;
    self.follow_selection = true;
    const node = self.rows.items[self.selected];

    if (key.matchesAny(&.{ Key.up, Key.kp_up }, .{})) {
        self.selected -|= 1;
    } else if (key.matchesAny(&.{ Key.down, Key.kp_down }, .{})) {
        if (self.selected + 1 < self.rows.items.len) self.selected += 1;
    } else if (key.matchesAny(&.{ Key.page_up, Key.kp_page_up }, .{})) {
        self.selected -|= self.page_size;
    } else if (key.matchesAny(&.{ Key.page_down, Key.kp_page_down }, .{})) {
        self.selected = @min(self.selected + self.page_size, self.rows.items.len - 1);
    } else if (key.matchesAny(&.{ Key.home, Key.kp_home }, .{})) {
        self.selected = 0;
    } else if (key.matchesAny(&.{ Key.end, Key.kp_end }, .{})) {
        self.selected = self.rows.items.len - 1;
    } else if (key.matchesAny(&.{ Key.enter, Key.kp_enter }, .{})) {
        switch (node.kind) {
            .file => return .{ .open_file = node.path },
            .directory => try self.setExpanded(io, node, !node.expanded),
        }
    } else if (key.matchesAny(&.{ Key.right, Key.kp_right }, .{})) {
        if (node.kind == .directory) try self.setExpanded(io, node, true);
    } else if (key.matchesAny(&.{ Key.left, Key.kp_left }, .{})) {
        if (node.kind == .directory and node.expanded) {
            try self.setExpanded(io, node, false);
        } else {
            self.selectParent();
        }
    }
    return .none;
}

/// Paths of the directories whose entries are loaded, each folder first.
pub fn loadedDirectories(self: *FileTree, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    for (self.roots.items) |root| try self.appendLoaded(root, out);
}

fn appendLoaded(self: *FileTree, node: *Node, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (!node.loaded) return;
    try out.append(self.allocator, node.path);
    for (node.children.items) |*child| {
        if (child.kind == .directory) try self.appendLoaded(child, out);
    }
}

/// Reads the loaded directories again, keeping expanded directories open
/// and the selection on the same path if it still exists. Directories that
/// can no longer be read are left empty.
pub fn refresh(self: *FileTree, io: std.Io) !void {
    const selected_path: ?[]u8 = if (self.rows.items.len == 0)
        null
    else
        try self.allocator.dupe(u8, self.rows.items[self.selected].path);
    defer if (selected_path) |path| self.allocator.free(path);
    const selected_index = self.selected;
    // The old nodes are freed below; nothing may point at them meanwhile.
    self.rows.clearRetainingCapacity();

    for (self.roots.items) |root| {
        var old = root.children;
        root.children = .empty;
        defer {
            for (old.items) |*child| child.deinit(self.allocator);
            old.deinit(self.allocator);
        }
        try self.reload(io, root, old.items);
    }
    try self.rebuildRows();

    self.selected = @min(selected_index, self.rows.items.len -| 1);
    if (selected_path) |path| {
        for (self.rows.items, 0..) |node, i| {
            if (std.mem.eql(u8, node.path, path)) {
                self.selected = i;
                break;
            }
        }
    }
}

/// Loads `node`'s children again; `previous` are the ones it had, whose
/// state carries over by name.
fn reload(self: *FileTree, io: std.Io, node: *Node, previous: []const Node) Allocator.Error!void {
    node.loaded = true;
    self.loadChildren(io, node) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    for (node.children.items) |*child| {
        if (child.kind != .directory) continue;
        for (previous) |old| {
            if (old.kind != .directory or !std.mem.eql(u8, old.name, child.name)) continue;
            if (old.loaded) try self.reload(io, child, old.children.items);
            child.expanded = old.expanded;
            break;
        }
    }
}

fn setExpanded(self: *FileTree, io: std.Io, node: *Node, expanded: bool) !void {
    if (expanded and !node.loaded) try self.loadChildren(io, node);
    node.expanded = expanded;
    try self.rebuildRows();
}

/// The parent is the nearest row above with a smaller depth.
fn selectParent(self: *FileTree) void {
    const depth = self.rows.items[self.selected].depth;
    var i = self.selected;
    while (i > 0) {
        i -= 1;
        if (self.rows.items[i].depth < depth) {
            self.selected = i;
            return;
        }
    }
}

pub fn draw(self: *FileTree, win: vaxis.Window, theme: Theme, focused: bool) void {
    self.rect = .of(win);
    if (win.height == 0) return;
    self.page_size = win.height;

    if (self.follow_selection) {
        if (self.selected < self.scroll) self.scroll = self.selected;
        if (self.selected >= self.scroll + win.height) self.scroll = self.selected - win.height + 1;
    }
    self.scroll = @min(self.scroll, self.rows.items.len -| win.height);

    var screen_row: u16 = 0;
    while (screen_row < win.height) : (screen_row += 1) {
        const index = self.scroll + screen_row;
        if (index >= self.rows.items.len) break;
        const node = self.rows.items[index];
        const highlighted = index == self.selected and focused;

        var style = if (node.kind == .directory) theme.directory else vaxis.Style{};
        if (highlighted) {
            style.fg = theme.selected.fg;
            style.bg = theme.selected.bg;
            style.reverse = theme.selected.reverse;
            win.child(.{ .y_off = screen_row, .height = 1 }).fill(.{ .style = theme.selected });
        } else if (index == self.selected) {
            style.bold = true;
        }

        const marker: []const u8 = switch (node.kind) {
            .directory => if (node.expanded) "▾ " else "▸ ",
            .file => "  ",
        };
        var after_marker = win.printSegment(.{ .text = marker, .style = style }, .{
            .row_offset = screen_row,
            .col_offset = @intCast(@min(node.depth * 2, win.width)),
            .wrap = .none,
        });
        if (self.icons) {
            const icon = switch (node.kind) {
                .directory => if (node.expanded) file_icons.folder_open else file_icons.folder,
                .file => file_icons.forFile(node.name),
            };
            _ = win.printSegment(.{ .text = icon, .style = style }, .{
                .row_offset = screen_row,
                .col_offset = after_marker.col,
                .wrap = .none,
            });
            after_marker.col +|= 2;
        }
        _ = win.printSegment(.{ .text = node.label, .style = style }, .{
            .row_offset = screen_row,
            .col_offset = after_marker.col,
            .wrap = .none,
        });
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn rowPaths(tree: *FileTree, root: []const u8, out: *std.ArrayList(u8)) !void {
    out.clearRetainingCapacity();
    for (tree.rows.items) |node| {
        if (node.depth == 0) {
            try out.appendSlice(testing.allocator, "/");
        } else {
            try out.appendSlice(testing.allocator, node.path[root.len + 1 ..]);
        }
        try out.append(testing.allocator, if (node.expanded) '+' else ' ');
    }
}

test "refresh keeps expanded directories and the selection" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/x.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "m.zig", .data = "" });

    const root = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root);
    var tree = FileTree.init(testing.allocator);
    defer tree.deinit();
    try tree.addFolder(io, root);
    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(testing.allocator);

    _ = try tree.handleKey(io, .{ .codepoint = Key.down });
    _ = try tree.handleKey(io, .{ .codepoint = Key.enter }); // a
    _ = try tree.handleKey(io, .{ .codepoint = Key.down });
    _ = try tree.handleKey(io, .{ .codepoint = Key.enter }); // a/b
    _ = try tree.handleKey(io, .{ .codepoint = Key.down });
    _ = try tree.handleKey(io, .{ .codepoint = Key.down }); // m.zig
    try rowPaths(&tree, root, &paths);
    try testing.expectEqualStrings("/+a+a/b+a/b/x.zig m.zig ", paths.items);

    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/new.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.zig", .data = "" });
    try tree.refresh(io);
    try rowPaths(&tree, root, &paths);
    try testing.expectEqualStrings("/+a+a/b+a/b/new.zig a/b/x.zig c.zig m.zig ", paths.items);
    try testing.expectEqualStrings("m.zig", tree.rows.items[tree.selected].name);
}

fn mouseAt(col: i32, row: i32, button: mouse.Button, clicks: u8) mouse.Event {
    return .{ .col = col, .row = row, .button = button, .kind = .press, .clicks = clicks };
}

test "the mouse selects, opens and closes rows, and asks for the context menu" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/x.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "m.zig", .data = "" });

    const root = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root);
    var tree = FileTree.init(testing.allocator);
    defer tree.deinit();
    try tree.addFolder(io, root);
    tree.rect = .{ .x = 10, .y = 5, .width = 20, .height = 10 };
    tree.page_size = 10;
    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(testing.allocator);

    // Row 1 is "a": its arrow is at columns 2 and 3.
    _ = try tree.handleMouse(io, mouseAt(12, 6, .left, 1));
    try rowPaths(&tree, root, &paths);
    try testing.expectEqualStrings("/+a+a/x.zig m.zig ", paths.items);
    try testing.expectEqual(@as(usize, 1), tree.selected);
    // The double click's second press on the arrow changes nothing.
    _ = try tree.handleMouse(io, mouseAt(12, 6, .left, 2));
    try rowPaths(&tree, root, &paths);
    try testing.expectEqualStrings("/+a+a/x.zig m.zig ", paths.items);
    // A double click on the name closes it.
    _ = try tree.handleMouse(io, mouseAt(16, 6, .left, 1));
    _ = try tree.handleMouse(io, mouseAt(16, 6, .left, 2));
    try rowPaths(&tree, root, &paths);
    try testing.expectEqualStrings("/+a m.zig ", paths.items);

    // A double click on a file opens it.
    try testing.expect(try tree.handleMouse(io, mouseAt(16, 7, .left, 1)) == .none);
    const open = try tree.handleMouse(io, mouseAt(16, 7, .left, 2));
    try testing.expect(std.mem.endsWith(u8, open.open_file, "/m.zig"));

    // The right button selects the row; below the rows it asks for the
    // menu without one.
    const menu = try tree.handleMouse(io, mouseAt(16, 6, .right, 1));
    try testing.expect(menu.context_menu.? == tree.rows.items[1]);
    try testing.expectEqual(@as(usize, 1), tree.selected);
    try testing.expect((try tree.handleMouse(io, mouseAt(16, 12, .right, 1))).context_menu == null);
    try testing.expect(try tree.handleMouse(io, mouseAt(16, 12, .left, 1)) == .none);
    try testing.expectEqual(@as(usize, 1), tree.selected);
}

test "folders are added once and closed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "one/x");
    try tmp.dir.createDirPath(io, "two");
    try tmp.dir.writeFile(io, .{ .sub_path = "two/t.zig", .data = "" });
    const base = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(base);
    const one = try std.fmt.allocPrint(testing.allocator, "{s}/one/", .{base});
    defer testing.allocator.free(one);
    const two = try std.fmt.allocPrint(testing.allocator, "{s}/two", .{base});
    defer testing.allocator.free(two);
    const file = try std.fmt.allocPrint(testing.allocator, "{s}/two/t.zig", .{base});
    defer testing.allocator.free(file);

    var tree = FileTree.init(testing.allocator);
    defer tree.deinit();
    try testing.expectEqual(0, tree.rows.items.len);
    try tree.addFolder(io, one);
    try tree.addFolder(io, two);
    try testing.expectError(error.AlreadyOpen, tree.addFolder(io, one));
    try testing.expectError(error.NotADirectory, tree.addFolder(io, file));
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(testing.allocator);
    for (tree.rows.items) |node| {
        try names.appendSlice(testing.allocator, node.label);
        try names.append(testing.allocator, ' ');
    }
    try testing.expectEqualStrings("one x two t.zig ", names.items);
    // The trailing separator is dropped from the path.
    try testing.expect(std.mem.endsWith(u8, tree.rows.items[0].path, "/one"));
    // The new folder is selected.
    try testing.expectEqual(1, tree.selectedFolder());
    try tree.closeFolder(0);
    try testing.expectEqual(2, tree.rows.items.len);
    tree.closeAllFolders();
    try testing.expectEqual(0, tree.rows.items.len);
}
