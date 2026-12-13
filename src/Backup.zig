//! Backup > Take Backup: the project folder as a `.tar.gz` (the standard
//! library's tar writer and gzip compressor), written in the background
//! to `<backups>/<yyyy-MM-dd_hh-mm>/<folder>.tar.gz`.
//!
//! `.backupignore` in the project folder lists what to leave out, one pattern
//! per line (a subset of `.gitignore`'s): `#` starts a comment, a trailing
//! `/` matches folders only, a pattern with a `/` at its start or inside
//! is relative to the project folder and other patterns match a name at
//! any depth; `*` and `?` match within a name and `**` across folders.
//! Without the file, the suggested patterns are used.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const tar = std.tar;
const flate = std.compress.flate;

const Backup = @This();

pub const config_name = ".backupignore";

// ---------------------------------------------------------------------------
// Patterns
// ---------------------------------------------------------------------------

pub const Pattern = struct {
    glob: []const u8,
    dir_only: bool,
    /// Matched against the path from the project folder instead of the
    /// name.
    anchored: bool,
};

/// Patterns parsed from a `.backupignore` text, which they point into.
pub const Patterns = struct {
    text: []u8 = &.{},
    list: []Pattern = &.{},

    pub fn deinit(self: Patterns, allocator: Allocator) void {
        allocator.free(self.list);
        allocator.free(self.text);
    }

    /// Takes ownership of `text`.
    pub fn parse(allocator: Allocator, text: []u8) Allocator.Error!Patterns {
        errdefer allocator.free(text);
        var list: std.ArrayList(Pattern) = .empty;
        errdefer list.deinit(allocator);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            var line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var pattern: Pattern = .{ .glob = line, .dir_only = false, .anchored = false };
            if (line[line.len - 1] == '/') {
                pattern.dir_only = true;
                line = line[0 .. line.len - 1];
            }
            if (line.len > 0 and line[0] == '/') {
                pattern.anchored = true;
                line = line[1..];
            } else if (std.mem.indexOfScalar(u8, line, '/') != null) {
                pattern.anchored = true;
            }
            if (line.len == 0) continue;
            pattern.glob = line;
            try list.append(allocator, pattern);
        }
        return .{ .text = text, .list = try list.toOwnedSlice(allocator) };
    }

    /// Whether the entry at `path` (from the project folder, `/`
    /// separated) is left out.
    pub fn excludes(self: Patterns, path: []const u8, is_dir: bool) bool {
        const name = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0..];
        for (self.list) |pattern| {
            if (pattern.dir_only and !is_dir) continue;
            if (glob(pattern.glob, if (pattern.anchored) path else name)) return true;
        }
        return false;
    }
};

/// `*` matches any characters but `/`, `**` any characters, `?` one
/// character but `/`.
pub fn glob(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) return text.len == 0;
    switch (pattern[0]) {
        '*' => {
            const across = pattern.len > 1 and pattern[1] == '*';
            var rest = pattern[if (across) 2 else 1..];
            // "**/" also matches no folder at all.
            if (across and rest.len > 0 and rest[0] == '/') {
                if (glob(rest[1..], text)) return true;
            }
            var i: usize = 0;
            while (true) : (i += 1) {
                if (glob(rest, text[i..])) return true;
                if (i == text.len or (!across and text[i] == '/')) return false;
            }
            rest = undefined;
        },
        '?' => return text.len > 0 and text[0] != '/' and glob(pattern[1..], text[1..]),
        else => return text.len > 0 and text[0] == pattern[0] and glob(pattern[1..], text[1..]),
    }
}

// ---------------------------------------------------------------------------
// Suggestions
// ---------------------------------------------------------------------------

const Candidate = struct {
    pattern: []const u8,
    why: []const u8,
    /// Suggested when a folder of this name contains this file, so that a
    /// folder of the same name that holds sources is not left out.
    marker: ?[]const u8 = null,
};

/// Files that a build, a package manager or a tool makes again, so a
/// restored project does not need them.
const candidate_dirs = [_]Candidate{
    .{ .pattern = ".zig-cache/", .why = "Zig's build cache" },
    .{ .pattern = "zig-cache/", .why = "Zig's build cache (before 0.13)" },
    .{ .pattern = "zig-out/", .why = "Zig's build output" },
    .{ .pattern = "zig-pkg/", .why = "fetched Zig packages; `zig build` fetches them again" },
    .{ .pattern = "node_modules/", .why = "npm packages; `npm install` installs them again" },
    .{ .pattern = "target/", .why = "Cargo's build output", .marker = "CACHEDIR.TAG" },
    .{ .pattern = "__pycache__/", .why = "compiled Python" },
    .{ .pattern = ".pytest_cache/", .why = "pytest's cache" },
    .{ .pattern = ".mypy_cache/", .why = "mypy's cache" },
    .{ .pattern = ".venv/", .why = "a Python virtual environment", .marker = "pyvenv.cfg" },
    .{ .pattern = "venv/", .why = "a Python virtual environment", .marker = "pyvenv.cfg" },
    .{ .pattern = ".gradle/", .why = "Gradle's cache" },
    .{ .pattern = "CMakeFiles/", .why = "CMake's build files" },
};

const candidate_files = [_]Candidate{
    .{ .pattern = "*.o", .why = "object files" },
    .{ .pattern = "*.obj", .why = "object files" },
    .{ .pattern = "*.pyc", .why = "compiled Python" },
    .{ .pattern = "CMakeCache.txt", .why = "CMake's cache" },
    .{ .pattern = "*.swp", .why = "Vim's swap files" },
    .{ .pattern = "*~", .why = "editors' backup copies" },
    .{ .pattern = ".DS_Store", .why = "macOS folder settings" },
    .{ .pattern = "Thumbs.db", .why = "Windows thumbnails" },
};

/// A `.backupignore` for the folder `root`: the syntax, then the candidates
/// found in it. The Zig folders are suggested for a folder with a
/// `build.zig` even before a build made them.
pub fn suggest(allocator: Allocator, io: Io, root: []const u8) ![]u8 {
    var found: [candidate_dirs.len + candidate_files.len]bool = @splat(false);
    var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    if (dir.statFile(io, "build.zig", .{})) |_| {
        found[0] = true;
        found[2] = true;
    } else |_| {}

    var walker = try dir.walkSelectively(allocator);
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            if (std.mem.eql(u8, entry.basename, ".git")) continue;
            const index = for (candidate_dirs, 0..) |candidate, i| {
                if (std.mem.eql(u8, candidate.pattern[0 .. candidate.pattern.len - 1], entry.basename)) break i;
            } else null;
            if (index) |i| {
                const marker = candidate_dirs[i].marker;
                if (marker == null or isFileIn(io, entry.dir, entry.basename, marker.?)) {
                    found[i] = true;
                    continue;
                }
            }
            walker.enter(io, entry) catch {};
        } else {
            for (candidate_files, 0..) |candidate, i| {
                if (glob(candidate.pattern, entry.basename)) found[candidate_dirs.len + i] = true;
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator,
        \\# What Backup > Take Backup leaves out of this folder.
        \\# One pattern per line; a line starting with # is a comment.
        \\#   name     a file or folder with this name, at any depth
        \\#   name/    a folder only
        \\#   /path    from this folder (as is any pattern with a / inside)
        \\#   * ?      any characters / one character, within a name
        \\#   **       any characters, across folders
        \\#
        \\# Suggested: what a build or a tool makes again, so a restored
        \\# copy does not need it. .git is kept: it holds the history.
        \\
    , .{});
    var any = false;
    inline for (.{ candidate_dirs, candidate_files }, .{ 0, candidate_dirs.len }) |list, offset| {
        for (list, 0..) |candidate, i| {
            if (!found[offset + i]) continue;
            any = true;
            try out.print(allocator, "\n# {s}\n{s}\n", .{ candidate.why, candidate.pattern });
        }
    }
    if (!any) try out.appendSlice(allocator, "\n# Nothing to suggest: everything in this folder is backed up.\n");
    return out.toOwnedSlice(allocator);
}

fn isFileIn(io: Io, parent: Io.Dir, dir_name: []const u8, file_name: []const u8) bool {
    var dir = parent.openDir(io, dir_name, .{}) catch return false;
    defer dir.close(io);
    _ = dir.statFile(io, file_name, .{}) catch return false;
    return true;
}

/// The patterns for `root`: its `.backupignore`, or the suggested ones.
/// `from_file` tells which.
pub fn loadPatterns(allocator: Allocator, io: Io, root: []const u8, from_file: *bool) !Patterns {
    const path = try std.fs.path.join(allocator, &.{ root, config_name });
    defer allocator.free(path);
    const text = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => {
            from_file.* = false;
            return Patterns.parse(allocator, try suggest(allocator, io, root));
        },
        else => return err,
    };
    from_file.* = true;
    return Patterns.parse(allocator, text);
}

// ---------------------------------------------------------------------------
// Writing the archive
// ---------------------------------------------------------------------------

pub const Stats = struct {
    files: usize = 0,
    folders: usize = 0,
    links: usize = 0,
    left_out: usize = 0,
    bytes: u64 = 0,
    archive_bytes: u64 = 0,
};

/// `<backups>/<yyyy-MM-dd_hh-mm>/<name>.tar.gz`, or `<name>-2.tar.gz` and
/// so on when taken; the folders are made. `local_time` is
/// "yyyy-MM-ddThh:mm:ss". Owned.
pub fn destination(allocator: Allocator, io: Io, backups: []const u8, local_time: []const u8, name: []const u8) ![]u8 {
    const stamp = try std.fmt.allocPrint(allocator, "{s}_{s}-{s}", .{ local_time[0..10], local_time[11..13], local_time[14..16] });
    defer allocator.free(stamp);
    const dir = try std.fs.path.join(allocator, &.{ backups, stamp });
    defer allocator.free(dir);
    try Io.Dir.cwd().createDirPath(io, dir);
    var n: usize = 1;
    while (true) : (n += 1) {
        const file_name = if (n == 1)
            try std.fmt.allocPrint(allocator, "{s}.tar.gz", .{name})
        else
            try std.fmt.allocPrint(allocator, "{s}-{d}.tar.gz", .{ name, n });
        defer allocator.free(file_name);
        const path = try std.fs.path.join(allocator, &.{ dir, file_name });
        _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return path,
            else => {
                allocator.free(path);
                return err;
            },
        };
        allocator.free(path);
    }
}

pub const Problem = struct {
    /// From the project folder.
    path: []u8,
    reason: []const u8,
};

/// Writes `root` to `dest` (a new file) under the folder name `name`,
/// leaving out what `patterns` exclude and `skip` (an absolute folder
/// path, such as the backups inside the project). Entries that cannot be
/// read are left out and listed in `problems`. Stops with
/// `error.Canceled` when `canceled` is set; a partial file is deleted.
pub fn write(
    allocator: Allocator,
    io: Io,
    root: []const u8,
    name: []const u8,
    patterns: Patterns,
    skip: ?[]const u8,
    dest: []const u8,
    canceled: *const std.atomic.Value(bool),
    problems: *std.ArrayList(Problem),
) !Stats {
    var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    const root_abs = try Io.Dir.cwd().realPathFileAlloc(io, root, allocator);
    defer allocator.free(root_abs);

    const file = try Io.Dir.cwd().createFile(io, dest, .{ .exclusive = true });
    var done = false;
    defer {
        file.close(io);
        if (!done) Io.Dir.cwd().deleteFile(io, dest) catch {};
    }
    var file_buffer: [64 * 1024]u8 = undefined;
    var file_writer = file.writerStreaming(io, &file_buffer);
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    const compress = try allocator.create(flate.Compress);
    defer allocator.destroy(compress);
    compress.* = try flate.Compress.init(&file_writer.interface, window, .gzip, .default);
    var archive: tar.Writer = .{ .underlying_writer = &compress.writer };

    var stats: Stats = .{};
    const root_stat = try dir.stat(io);
    try archive.writeDir(name, .{ .mode = modeOf(root_stat), .mtime = secondsOf(root_stat) });

    var walker = try dir.walkSelectively(allocator);
    defer walker.deinit();
    var path_buffer: std.ArrayList(u8) = .empty;
    defer path_buffer.deinit(allocator);
    var read_buffer: [64 * 1024]u8 = undefined;
    while (true) {
        if (canceled.load(.acquire)) return error.Canceled;
        const entry = walker.next(io) catch |err| {
            try addProblem(allocator, problems, "", @errorName(err));
            continue;
        } orelse break;
        const stat = entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false }) catch |err| {
            try addProblem(allocator, problems, entry.path, @errorName(err));
            continue;
        };
        const is_dir = stat.kind == .directory;
        if (patterns.excludes(entry.path, is_dir)) {
            stats.left_out += 1;
            continue;
        }
        path_buffer.clearRetainingCapacity();
        try path_buffer.print(allocator, "{s}/{s}", .{ name, entry.path });
        const archive_path = path_buffer.items;
        const options: tar.Writer.Options = .{ .mode = modeOf(stat), .mtime = secondsOf(stat) };
        switch (stat.kind) {
            .directory => {
                if (skip) |skip_path| {
                    const abs = try std.fs.path.join(allocator, &.{ root_abs, entry.path });
                    defer allocator.free(abs);
                    if (std.mem.eql(u8, abs, skip_path)) {
                        stats.left_out += 1;
                        continue;
                    }
                }
                try archive.writeDir(archive_path, options);
                stats.folders += 1;
                walker.enter(io, entry) catch |err| try addProblem(allocator, problems, entry.path, @errorName(err));
            },
            .sym_link => {
                var target: [std.fs.max_path_bytes]u8 = undefined;
                const len = entry.dir.readLink(io, entry.basename, &target) catch |err| {
                    try addProblem(allocator, problems, entry.path, @errorName(err));
                    continue;
                };
                try archive.writeLink(archive_path, target[0..len], options);
                stats.links += 1;
            },
            .file => {
                const source = entry.dir.openFile(io, entry.basename, .{}) catch |err| {
                    try addProblem(allocator, problems, entry.path, @errorName(err));
                    continue;
                };
                defer source.close(io);
                var reader = source.readerStreaming(io, &read_buffer);
                // The size when it was opened; a file that changes meanwhile
                // fails rather than making a broken archive.
                const size = (source.stat(io) catch stat).size;
                archive.writeFileStream(archive_path, size, &reader.interface, options) catch |err| switch (err) {
                    error.ReadFailed, error.EndOfStream => return error.FileChangedWhileReading,
                    else => |e| return e,
                };
                stats.files += 1;
                stats.bytes += size;
            },
            else => try addProblem(allocator, problems, entry.path, "not a file, folder or link"),
        }
    }
    try archive.finishPedantically();
    try compress.finish();
    try file_writer.interface.flush();
    stats.archive_bytes = file_writer.logicalPos();
    done = true;
    return stats;
}

fn addProblem(allocator: Allocator, problems: *std.ArrayList(Problem), path: []const u8, reason: []const u8) !void {
    const copy = try allocator.dupe(u8, path);
    errdefer allocator.free(copy);
    try problems.append(allocator, .{ .path = copy, .reason = reason });
}

fn modeOf(stat: Io.File.Stat) u32 {
    if (!@hasDecl(Io.File.Permissions, "toMode")) return 0;
    return @intCast(stat.permissions.toMode() & 0o7777);
}

fn secondsOf(stat: Io.File.Stat) u64 {
    return @intCast(@max(0, stat.mtime.toSeconds()));
}

// ---------------------------------------------------------------------------
// The background task
// ---------------------------------------------------------------------------

pub const Waker = struct {
    context: ?*anyopaque = null,
    wake: *const fn (?*anyopaque) void = noWake,

    fn noWake(_: ?*anyopaque) void {}
};

pub const Result = struct {
    stats: Stats = .{},
    err: ?anyerror = null,
    problems: []Problem = &.{},
    dest: []u8 = &.{},

    pub fn deinit(self: Result, allocator: Allocator) void {
        for (self.problems) |problem| allocator.free(problem.path);
        allocator.free(self.problems);
        allocator.free(self.dest);
    }
};

allocator: Allocator,
io: Io,
waker: Waker = .{},
task: ?Io.Future(void) = null,
canceled: std.atomic.Value(bool) = .init(false),
finished: std.atomic.Value(bool) = .init(false),

/// Owned by the task while it runs.
job: Job = undefined,

const Job = struct {
    root: []u8,
    name: []u8,
    patterns: Patterns,
    skip: ?[]u8,
    result: Result,
};

pub fn init(allocator: Allocator, io: Io) Backup {
    return .{ .allocator = allocator, .io = io };
}

pub fn running(self: Backup) bool {
    return self.task != null;
}

/// Starts writing `root` to `dest`; takes ownership of `patterns` and
/// `dest`.
pub fn start(self: *Backup, root: []const u8, patterns: Patterns, skip: ?[]const u8, dest: []u8) !void {
    std.debug.assert(self.task == null);
    var job: Job = .{ .root = &.{}, .name = &.{}, .patterns = patterns, .skip = null, .result = .{ .dest = dest } };
    errdefer freeJob(self.allocator, &job);
    job.root = try self.allocator.dupe(u8, root);
    job.name = try self.allocator.dupe(u8, std.fs.path.basename(root));
    if (skip) |path| job.skip = try self.allocator.dupe(u8, path);
    self.job = job;
    self.canceled.store(false, .release);
    self.finished.store(false, .release);
    self.task = self.io.concurrent(run, .{self}) catch |err| {
        self.job = undefined;
        return err;
    };
}

fn freeJob(allocator: Allocator, job: *Job) void {
    allocator.free(job.root);
    allocator.free(job.name);
    job.patterns.deinit(allocator);
    if (job.skip) |path| allocator.free(path);
    job.result.deinit(allocator);
}

fn run(self: *Backup) void {
    const job = &self.job;
    var problems: std.ArrayList(Problem) = .empty;
    if (write(self.allocator, self.io, job.root, job.name, job.patterns, job.skip, job.result.dest, &self.canceled, &problems)) |stats| {
        job.result.stats = stats;
    } else |err| {
        job.result.err = err;
    }
    job.result.problems = problems.toOwnedSlice(self.allocator) catch blk: {
        for (problems.items) |problem| self.allocator.free(problem.path);
        problems.deinit(self.allocator);
        break :blk &.{};
    };
    self.finished.store(true, .release);
    self.waker.wake(self.waker.context);
}

/// The result once the backup has finished, owned by the caller; null
/// while it runs or when none was started.
pub fn poll(self: *Backup) ?Result {
    if (self.task == null or !self.finished.load(.acquire)) return null;
    self.task.?.await(self.io);
    self.task = null;
    const result = self.job.result;
    self.job.result = .{};
    freeJob(self.allocator, &self.job);
    return result;
}

/// Stops a running backup and deletes its partial file.
pub fn stop(self: *Backup) void {
    if (self.task == null) return;
    self.canceled.store(true, .release);
    self.task.?.await(self.io);
    self.task = null;
    freeJob(self.allocator, &self.job);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test glob {
    try testing.expect(glob("*.o", "main.o"));
    try testing.expect(!glob("*.o", "main.oo"));
    try testing.expect(!glob("*.o", "src/main.o"));
    try testing.expect(glob("src/*.o", "src/main.o"));
    try testing.expect(glob("**/*.o", "a/b/main.o"));
    try testing.expect(glob("**/*.o", "main.o"));
    try testing.expect(glob("a/**", "a/b/c"));
    try testing.expect(glob("?.zig", "a.zig"));
    try testing.expect(!glob("?.zig", "ab.zig"));
    try testing.expect(glob("*~", "notes.txt~"));
}

test "patterns follow .gitignore's rules for slashes" {
    const text = try testing.allocator.dupe(u8,
        \\# comment
        \\zig-out/
        \\/notes.txt
        \\docs/*.pdf
        \\*.o
        \\
    );
    const patterns = try Patterns.parse(testing.allocator, text);
    defer patterns.deinit(testing.allocator);
    try testing.expectEqual(4, patterns.list.len);
    try testing.expect(patterns.excludes("zig-out", true));
    try testing.expect(patterns.excludes("sub/zig-out", true));
    try testing.expect(!patterns.excludes("zig-out", false));
    try testing.expect(patterns.excludes("notes.txt", false));
    try testing.expect(!patterns.excludes("sub/notes.txt", false));
    try testing.expect(patterns.excludes("docs/a.pdf", false));
    try testing.expect(!patterns.excludes("x/docs/a.pdf", false));
    try testing.expect(patterns.excludes("a/b/c.o", false));
}

test "suggestions, then an archive that leaves them out" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/src");
    try tmp.dir.createDirPath(io, "proj/.zig-cache/o");
    try tmp.dir.createDirPath(io, "proj/target");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/build.zig", .data = "// build\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.o", .data = "obj" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/.zig-cache/o/x", .data = "cache" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/target/notes.txt", .data = "sources, not Cargo's" });
    try tmp.dir.createDirPath(io, "out");

    const base = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer testing.allocator.free(base);
    const root = try std.fs.path.join(testing.allocator, &.{ base, "proj" });
    defer testing.allocator.free(root);

    const suggested = try suggest(testing.allocator, io, root);
    const patterns = try Patterns.parse(testing.allocator, suggested);
    defer patterns.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, suggested, "\n.zig-cache/\n") != null);
    try testing.expect(std.mem.indexOf(u8, suggested, "\nzig-out/\n") != null);
    try testing.expect(std.mem.indexOf(u8, suggested, "\n*.o\n") != null);
    // A "target" folder without Cargo's tag is not suggested.
    try testing.expect(std.mem.indexOf(u8, suggested, "target/") == null);

    const dest = try std.fs.path.join(testing.allocator, &.{ base, "out", "proj.tar.gz" });
    defer testing.allocator.free(dest);
    var canceled: std.atomic.Value(bool) = .init(false);
    var problems: std.ArrayList(Problem) = .empty;
    defer problems.deinit(testing.allocator);
    const stats = try write(testing.allocator, io, root, "proj", patterns, null, dest, &canceled, &problems);
    try testing.expectEqual(0, problems.items.len);
    try testing.expectEqual(3, stats.files);
    try testing.expectEqual(2, stats.left_out);

    // Read it back with the standard library.
    const file = try Io.Dir.cwd().openFile(io, dest, .{});
    defer file.close(io);
    var file_buffer: [4096]u8 = undefined;
    var file_reader = file.reader(io, &file_buffer);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress: flate.Decompress = .init(&file_reader.interface, .gzip, &window);
    var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var it: tar.Iterator = .init(&decompress.reader, .{ .file_name_buffer = &name_buffer, .link_name_buffer = &link_buffer });
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(testing.allocator);
    var entries: std.ArrayList([]u8) = .empty;
    defer {
        for (entries.items) |entry| testing.allocator.free(entry);
        entries.deinit(testing.allocator);
    }
    while (try it.next()) |entry| try entries.append(testing.allocator, try testing.allocator.dupe(u8, entry.name));
    std.mem.sort([]u8, entries.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    for (entries.items) |entry| try names.print(testing.allocator, "{s} ", .{entry});
    try testing.expectEqualStrings("proj proj/build.zig proj/src proj/src/main.zig proj/target proj/target/notes.txt ", names.items);
}
