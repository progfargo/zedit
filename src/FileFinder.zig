//! Listing files for Quick Open in the background, after LiteIDE's
//! FindFilesThread (utils/fileutil/findfilesthread.cpp) as QuickOpenFiles
//! starts it:
//!
//! - The folders are walked in order: the open file's folder, then the
//!   tree's folder. A folder already walked (by path) is not walked again.
//! - Each folder's entries come sorted by name ignoring case, directories
//!   and files mixed (QDir's default sorting); a directory is walked as soon
//!   as it comes. Hidden entries are skipped; links are followed.
//! - A file is listed if its suffix (after the last '.') is one of the
//!   editor's known ones and it is not open already; listing stops after
//!   `max` files.
//!
//! Deviation, to avoid a hang: a directory reached again through a link
//! cycle is not walked again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const FileFinder = @This();

/// QuickOpenFiles: QUICKOPEN_FILES_MAXCOUNT's default, past the open files.
pub const default_max = 100_000;

/// LiteIDE lists the suffixes of all its mime types (its own and those of
/// its Kate highlighters). zedit leaves out the database files LiteIDE
/// opens in its SQL editor, and adds Zig's.
pub const suffixes = [_][]const u8{
    "C",       "H",      "article", "awk",     "bash",  "bash_login", "bash_profile", "bashrc",
    "c",       "c++",    "cc",      "cmake",   "cpp",   "css",        "cxx",          "daml",
    "docbook", "ebuild", "eclass",  "gemspec", "go",    "gohtml",     "gop",          "gox",
    "h",       "h++",    "hcc",     "hh",      "hpp",   "htm",        "html",         "hxx",
    "java",    "js",     "json",    "less",    "lua",   "markdown",   "md",           "mk",
    "mmd",     "moc",    "pl",      "plist",   "pm",    "profile",    "py",           "pyw",
    "ql",      "qss",    "rake",    "rb",      "rc",    "rdf",        "rjs",          "rs",
    "rss",     "rxml",   "sh",      "shtm",    "shtml", "slide",      "tcl",          "text",
    "tk",      "tmpl",   "toml",    "tpl",     "wlua",  "wpy",        "xgo",          "xml",
    "xspf",    "y",      "yaml",    "yml",     "yy",    "zig",        "zon",
};

pub const Waker = struct {
    context: ?*anyopaque = null,
    wake: *const fn (?*anyopaque) void = noWake,

    fn noWake(_: ?*anyopaque) void {}
};

allocator: Allocator,
io: Io,
waker: Waker = .{},
running: bool = false,
task: ?Io.Future(void) = null,
canceled: std.atomic.Value(bool) = .init(false),

/// Owned by the task while it runs.
job: Job = undefined,

/// Shared with the task; guarded by `mutex`.
mutex: Io.Mutex = .init,
pending: std.ArrayList([]u8) = .empty,
finished: bool = false,

const Job = struct {
    folders: [][]u8,
    except: std.StringHashMapUnmanaged(void) = .empty,
    max: usize,
    count: usize = 0,
    /// FindFilesThread::m_processFolderSet.
    processed: std.StringHashMapUnmanaged(void) = .empty,
    /// Real paths, against link cycles.
    visited: std.StringHashMapUnmanaged(void) = .empty,
    batch: std.ArrayList([]u8) = .empty,
};

pub fn init(allocator: Allocator, io: Io) FileFinder {
    return .{ .allocator = allocator, .io = io };
}

pub fn deinit(self: *FileFinder) void {
    self.stop();
    self.clearPending();
    self.pending.deinit(self.allocator);
    self.* = undefined;
}

fn clearPending(self: *FileFinder) void {
    for (self.pending.items) |path| self.allocator.free(path);
    self.pending.clearRetainingCapacity();
}

/// Starts listing, stopping a listing that is running. `except` are the
/// paths of the open files.
pub fn start(self: *FileFinder, folders: []const []const u8, except: []const []const u8, max: usize) !void {
    self.stop();
    var job: Job = .{ .folders = &.{}, .max = max };
    errdefer freeJob(self.allocator, &job);
    job.folders = try self.allocator.alloc([]u8, folders.len);
    for (job.folders) |*folder| folder.* = &.{};
    for (folders, job.folders) |folder, *copy| copy.* = try self.allocator.dupe(u8, folder);
    for (except) |path| {
        const gop = try job.except.getOrPut(self.allocator, path);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.allocator.dupe(u8, path) catch |err| {
                job.except.removeByPtr(gop.key_ptr);
                return err;
            };
        }
    }

    self.clearPending();
    self.finished = false;
    self.canceled.store(false, .release);
    self.job = job;
    self.task = try self.io.concurrent(run, .{self});
    self.running = true;
}

fn freeKeys(allocator: Allocator, map: *std.StringHashMapUnmanaged(void)) void {
    var keys = map.keyIterator();
    while (keys.next()) |key| allocator.free(key.*);
    map.deinit(allocator);
}

fn freeJob(allocator: Allocator, job: *Job) void {
    for (job.folders) |folder| allocator.free(folder);
    allocator.free(job.folders);
    freeKeys(allocator, &job.except);
    freeKeys(allocator, &job.processed);
    freeKeys(allocator, &job.visited);
    for (job.batch.items) |path| allocator.free(path);
    job.batch.deinit(allocator);
}

/// FindFilesThread::stop.
pub fn stop(self: *FileFinder) void {
    if (self.task == null) return;
    self.canceled.store(true, .release);
    self.task.?.await(self.io);
    self.task = null;
    freeJob(self.allocator, &self.job);
    self.running = false;
}

/// Moves new paths into `out` (taking ownership); true once the listing is
/// complete. Null while nothing is being listed.
pub fn poll(self: *FileFinder, out: *std.ArrayList([]u8)) Allocator.Error!?bool {
    if (!self.running) return null;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try out.appendSlice(self.allocator, self.pending.items);
    self.pending.clearRetainingCapacity();
    const finished = self.finished;
    if (finished) {
        self.mutex.unlock(self.io);
        self.task.?.await(self.io);
        self.mutex.lockUncancelable(self.io);
        self.task = null;
        freeJob(self.allocator, &self.job);
        self.running = false;
    }
    return finished;
}

fn run(self: *FileFinder) void {
    for (self.job.folders) |folder| self.walk(folder);
    self.mutex.lockUncancelable(self.io);
    self.finished = true;
    self.mutex.unlock(self.io);
    self.waker.wake(self.waker.context);
}

fn isCanceled(self: *FileFinder) bool {
    return self.canceled.load(.acquire);
}

/// FindFilesThread::sendResult, every `block` files and at the end of a
/// folder.
const block = 10;

fn send(self: *FileFinder) void {
    if (self.job.batch.items.len == 0) return;
    self.mutex.lockUncancelable(self.io);
    const was_empty = self.pending.items.len == 0;
    self.pending.appendSlice(self.allocator, self.job.batch.items) catch {
        self.mutex.unlock(self.io);
        return;
    };
    self.job.batch.clearRetainingCapacity();
    self.mutex.unlock(self.io);
    if (was_empty) self.waker.wake(self.waker.context);
}

const Entry = struct {
    name: []u8,
    kind: enum { file, dir },

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.ascii.lessThanIgnoreCase(a.name, b.name);
    }
};

/// Children of "." get plain relative paths ("src", not "./src"), as the
/// file tree names them.
fn joinPath(allocator: Allocator, folder: []const u8, name: []const u8) ![]u8 {
    if (std.mem.eql(u8, folder, ".")) return allocator.dupe(u8, name);
    return std.fs.path.join(allocator, &.{ folder, name });
}

/// QFileInfo::suffix.
pub fn suffix(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    return name[dot + 1 ..];
}

pub fn isKnownSuffix(name: []const u8) bool {
    const ext = suffix(name);
    for (suffixes) |known| {
        if (std.mem.eql(u8, known, ext)) return true;
    }
    return false;
}

/// FindFilesThread::findFolder.
fn walk(self: *FileFinder, folder: []const u8) void {
    const allocator = self.allocator;
    const io = self.io;
    if (self.isCanceled()) return;
    {
        const gop = self.job.processed.getOrPut(allocator, folder) catch return;
        if (gop.found_existing) return;
        gop.key_ptr.* = allocator.dupe(u8, folder) catch {
            self.job.processed.removeByPtr(gop.key_ptr);
            return;
        };
    }
    var dir = Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return;
    defer dir.close(io);
    if (!self.markVisited(dir)) return;

    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |e| allocator.free(e.name);
        entries.deinit(allocator);
    }
    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const kind: enum { file, dir, other } = switch (entry.kind) {
            .file => .file,
            .directory => .dir,
            .sym_link, .unknown => target: {
                const stat = dir.statFile(io, entry.name, .{}) catch break :target .other;
                break :target switch (stat.kind) {
                    .file => .file,
                    .directory => .dir,
                    else => .other,
                };
            },
            else => .other,
        };
        if (kind == .other) continue;
        const name = allocator.dupe(u8, entry.name) catch return;
        entries.append(allocator, .{ .name = name, .kind = if (kind == .dir) .dir else .file }) catch {
            allocator.free(name);
            return;
        };
    }
    std.mem.sort(Entry, entries.items, {}, Entry.lessThan);

    defer self.send();
    for (entries.items) |entry| {
        if (self.isCanceled()) return;
        const path = joinPath(allocator, folder, entry.name) catch return;
        switch (entry.kind) {
            .dir => {
                defer allocator.free(path);
                self.walk(path);
            },
            .file => {
                if (!isKnownSuffix(entry.name) or self.job.except.contains(path)) {
                    allocator.free(path);
                    continue;
                }
                self.job.count += 1;
                if (self.job.count > self.job.max) {
                    allocator.free(path);
                    return;
                }
                self.job.batch.append(allocator, path) catch {
                    allocator.free(path);
                    return;
                };
            },
        }
        if (self.job.batch.items.len >= block) self.send();
    }
}

/// Records the directory's real path; false if it was already visited.
fn markVisited(self: *FileFinder, dir: Io.Dir) bool {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = dir.realPath(self.io, &buffer) catch return true;
    const gop = self.job.visited.getOrPut(self.allocator, buffer[0..len]) catch return true;
    if (gop.found_existing) return false;
    gop.key_ptr.* = self.allocator.dupe(u8, buffer[0..len]) catch {
        self.job.visited.removeByPtr(gop.key_ptr);
        return true;
    };
    return true;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn collect(finder: *FileFinder, out: *std.ArrayList([]u8)) !void {
    while (true) {
        if (try finder.poll(out)) |finished| {
            if (finished) return;
        } else return;
        try finder.io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "listing follows FindFilesThread" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "B/deep");
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.ZIG", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Makefile", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.md", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "B/open.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "B/deep/x.go", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config.toml", .data = "" });

    const root = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(root);
    const sub = try std.fmt.allocPrint(testing.allocator, "{s}/B", .{root});
    defer testing.allocator.free(sub);
    const open = try std.fmt.allocPrint(testing.allocator, "{s}/open.zig", .{sub});
    defer testing.allocator.free(open);

    var finder: FileFinder = .init(testing.allocator, io);
    defer finder.deinit();
    var out: std.ArrayList([]u8) = .empty;
    defer {
        for (out.items) |path| testing.allocator.free(path);
        out.deinit(testing.allocator);
    }
    // The open file's folder first; the root then skips it.
    try finder.start(&.{ sub, root }, &.{open}, default_max);
    try collect(&finder, &out);

    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(testing.allocator);
    for (out.items) |path| {
        try names.appendSlice(testing.allocator, path[root.len + 1 ..]);
        try names.append(testing.allocator, ' ');
    }
    try testing.expectEqualStrings("B/deep/x.go a.zig notes.md ", names.items);

    for (out.items) |path| testing.allocator.free(path);
    out.clearRetainingCapacity();
    try finder.start(&.{root}, &.{}, 2);
    try collect(&finder, &out);
    try testing.expectEqual(2, out.items.len);
}
