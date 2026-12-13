//! Watching the open files and the tree's loaded folders for changes made
//! outside zedit, as LiteIDE's QFileSystemWatcher does for FileManager and
//! the folder view. A background task checks every `interval` whether a
//! watched path's modification time or size changed, or whether it appeared
//! or disappeared, and reports each path once per change.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const FileWatcher = @This();

pub const interval: Io.Duration = .fromMilliseconds(500);

pub const Waker = struct {
    context: ?*anyopaque = null,
    wake: *const fn (?*anyopaque) void = noWake,

    fn noWake(_: ?*anyopaque) void {}
};

pub const Kind = enum { file, directory };

/// What the last check saw; null when the path did not exist.
const Seen = ?struct { mtime: i96, size: u64 };

const Watch = struct {
    path: []u8,
    kind: Kind,
    seen: Seen,
};

allocator: Allocator,
io: Io,
waker: Waker = .{},
task: ?Io.Future(void) = null,

/// Guarded by `mutex`, shared with the task.
mutex: Io.Mutex = .init,
watches: std.ArrayList(Watch) = .empty,
changed_files: std.ArrayList([]u8) = .empty,
changed_directories: std.ArrayList([]u8) = .empty,

pub fn init(allocator: Allocator, io: Io) FileWatcher {
    return .{ .allocator = allocator, .io = io };
}

pub fn deinit(self: *FileWatcher) void {
    self.stop();
    for (self.watches.items) |watch| self.allocator.free(watch.path);
    self.watches.deinit(self.allocator);
    freePaths(self.allocator, &self.changed_files);
    freePaths(self.allocator, &self.changed_directories);
    self.* = undefined;
}

fn freePaths(allocator: Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |path| allocator.free(path);
    list.deinit(allocator);
}

pub fn start(self: *FileWatcher) !void {
    if (self.task != null) return;
    self.task = try self.io.concurrent(run, .{self});
}

/// Stops the task. Call before the event loop stops, since it wakes the
/// loop.
pub fn stop(self: *FileWatcher) void {
    if (self.task) |*task| task.cancel(self.io);
    self.task = null;
}

fn look(io: Io, path: []const u8, kind: Kind) Seen {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    const is_directory = stat.kind == .directory;
    if (is_directory != (kind == .directory)) return null;
    return .{ .mtime = stat.mtime.nanoseconds, .size = if (is_directory) 0 else stat.size };
}

/// Sets the paths to watch. Paths already watched keep what was last seen
/// of them; new ones are looked at now, so changes from here on count.
pub fn setWatches(self: *FileWatcher, files: []const []const u8, directories: []const []const u8) !void {
    var next: std.ArrayList(Watch) = .empty;
    errdefer {
        for (next.items) |watch| self.allocator.free(watch.path);
        next.deinit(self.allocator);
    }
    try next.ensureTotalCapacity(self.allocator, files.len + directories.len);

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for ([_][]const []const u8{ files, directories }, [_]Kind{ .file, .directory }) |paths, kind| {
        for (paths) |path| {
            const seen: Seen = for (self.watches.items) |watch| {
                if (watch.kind == kind and std.mem.eql(u8, watch.path, path)) break watch.seen;
            } else look(self.io, path, kind);
            next.appendAssumeCapacity(.{ .path = try self.allocator.dupe(u8, path), .kind = kind, .seen = seen });
        }
    }
    for (self.watches.items) |watch| self.allocator.free(watch.path);
    self.watches.deinit(self.allocator);
    self.watches = next;
}

/// Whether `paths` are exactly the watched paths of `kind`, in order.
pub fn watching(self: *FileWatcher, kind: Kind, paths: []const []const u8) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var i: usize = 0;
    for (self.watches.items) |watch| {
        if (watch.kind != kind) continue;
        if (i >= paths.len or !std.mem.eql(u8, watch.path, paths[i])) return false;
        i += 1;
    }
    return i == paths.len;
}

/// Moves the changed paths into `files` and `directories` (taking
/// ownership).
pub fn takeChanges(self: *FileWatcher, files: *std.ArrayList([]u8), directories: *std.ArrayList([]u8)) Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try files.ensureUnusedCapacity(self.allocator, self.changed_files.items.len);
    try directories.ensureUnusedCapacity(self.allocator, self.changed_directories.items.len);
    files.appendSliceAssumeCapacity(self.changed_files.items);
    directories.appendSliceAssumeCapacity(self.changed_directories.items);
    self.changed_files.clearRetainingCapacity();
    self.changed_directories.clearRetainingCapacity();
}

fn run(self: *FileWatcher) void {
    while (true) {
        self.io.sleep(interval, .awake) catch return;
        self.check() catch return;
    }
}

fn check(self: *FileWatcher) Io.Cancelable!void {
    try self.io.checkCancel();
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const had_changes = self.changed_files.items.len + self.changed_directories.items.len > 0;
    var changed = false;
    for (self.watches.items) |*watch| {
        const seen = look(self.io, watch.path, watch.kind);
        if (std.meta.eql(seen, watch.seen)) continue;
        watch.seen = seen;
        const list = if (watch.kind == .file) &self.changed_files else &self.changed_directories;
        if (contains(list.items, watch.path)) continue;
        const copy = self.allocator.dupe(u8, watch.path) catch continue;
        list.append(self.allocator, copy) catch {
            self.allocator.free(copy);
            continue;
        };
        changed = true;
    }
    if (changed and !had_changes) self.waker.wake(self.waker.context);
}

fn contains(paths: []const []u8, path: []const u8) bool {
    for (paths) |p| {
        if (std.mem.eql(u8, p, path)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "changes, removals and new entries are reported once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "a" });
    const root = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root);
    const file = try std.fmt.allocPrint(testing.allocator, "{s}/a.zig", .{root});
    defer testing.allocator.free(file);

    var watcher: FileWatcher = .init(testing.allocator, io);
    defer watcher.deinit();
    try watcher.setWatches(&.{file}, &.{root});
    try testing.expect(watcher.watching(.file, &.{file}));
    try testing.expect(!watcher.watching(.directory, &.{}));

    var files: std.ArrayList([]u8) = .empty;
    defer freePaths(testing.allocator, &files);
    var directories: std.ArrayList([]u8) = .empty;
    defer freePaths(testing.allocator, &directories);

    try watcher.check();
    try watcher.takeChanges(&files, &directories);
    try testing.expectEqual(0, files.items.len + directories.items.len);

    // A different size is a change even within the same clock tick.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "abc" });
    try watcher.check();
    try watcher.check();
    try watcher.takeChanges(&files, &directories);
    try testing.expectEqual(1, files.items.len);
    try testing.expectEqualStrings(file, files.items[0]);

    try tmp.dir.deleteFile(io, "a.zig");
    try tmp.dir.writeFile(io, .{ .sub_path = "new.zig", .data = "" });
    try watcher.check();
    try watcher.takeChanges(&files, &directories);
    try testing.expectEqual(2, files.items.len);
    // The directory's modification time changes when entries come and go;
    // a file system with coarse timestamps may not show it at once.
    try testing.expect(directories.items.len <= 1);
}
