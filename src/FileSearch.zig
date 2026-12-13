//! Searching files on disk in the background, after LiteIDE's FindThread
//! (litefind/filesearch.cpp):
//!
//! - In each directory, the files whose names match one of the `;`-separated
//!   wildcard filters come first, then the subdirectories (when "scan
//!   subdirectories" is on); both sorted by name ignoring case. Hidden
//!   entries are skipped (QDir's default), symbolic links to files are
//!   skipped (QDir::NoSymLinks) and symbolic links to directories are
//!   followed.
//! - A file whose first 32 bytes look binary (HasBinaryData) is skipped.
//! - Lines end at "\n", "\r\n" or "\r" (QTextStream::readLine). Every
//!   non-overlapping match on a line is a result.
//! - Plain text with "match whole word" uses the find panel's rule; a regular
//!   expression with it becomes `\b<expression>\b`, as LiteIDE builds it.
//!
//! Deviations, each to avoid a hang: directories already visited (through a
//! link cycle) are not entered again, empty regular-expression matches are
//! skipped, and the search stops after `max_matches` results (Qt Creator's
//! result view asks whether to go on at that point).

const std = @import("std");
const search = @import("search.zig");
const Regex = @import("Regex.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const FileSearch = @This();

pub const max_matches = 200_000;
/// Larger files are skipped.
const max_file_size = 1 << 30;

pub const Options = struct {
    text: []const u8,
    path: []const u8,
    filter: []const u8,
    match_word: bool,
    match_case: bool,
    regex: bool,
    sub_dirs: bool,
};

pub const Match = struct {
    /// Index into the list of files with matches.
    file: usize,
    /// 1-based.
    line: usize,
    /// Byte offset of the match in `text`.
    column: usize,
    len: usize,
    /// The whole line, owned.
    text: []u8,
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
pending_files: std.ArrayList([]u8) = .empty,
pending: std.ArrayList(Match) = .empty,
finished: bool = false,
stopped_at_limit: bool = false,

const Job = struct {
    finder: search.Finder,
    root: []u8,
    filters: [][]u8,
    sub_dirs: bool,
    files_announced: usize = 0,
    /// The file of the last result, to group results by file.
    last_file: std.ArrayList(u8) = .empty,
    match_count: usize = 0,
    visited: std.StringHashMapUnmanaged(void) = .empty,
};

pub fn init(allocator: Allocator, io: Io) FileSearch {
    return .{ .allocator = allocator, .io = io };
}

pub fn deinit(self: *FileSearch) void {
    self.stop();
    self.clearPending();
    self.pending_files.deinit(self.allocator);
    self.pending.deinit(self.allocator);
    self.* = undefined;
}

fn clearPending(self: *FileSearch) void {
    for (self.pending_files.items) |path| self.allocator.free(path);
    self.pending_files.clearRetainingCapacity();
    for (self.pending.items) |match| self.allocator.free(match.text);
    self.pending.clearRetainingCapacity();
}

/// Starts a search, stopping one that is running. Fails with
/// `error.InvalidPattern` (and fills `diagnostic`) for a bad expression.
pub fn start(self: *FileSearch, options: Options, diagnostic: *Regex.Diagnostic) !void {
    self.stop();
    var job = try makeJob(self.allocator, options, diagnostic);
    errdefer freeJob(self.allocator, &job);

    self.clearPending();
    self.finished = false;
    self.stopped_at_limit = false;
    self.canceled.store(false, .release);
    self.job = job;
    self.task = try self.io.concurrent(run, .{self});
    self.running = true;
}

fn makeJob(allocator: Allocator, options: Options, diagnostic: *Regex.Diagnostic) !Job {
    const pattern = if (options.regex and options.match_word)
        try std.fmt.allocPrint(allocator, "\\b{s}\\b", .{options.text})
    else
        try allocator.dupe(u8, options.text);
    defer allocator.free(pattern);
    var finder = try search.Finder.init(allocator, .{
        .text = pattern,
        .match_word = options.match_word and !options.regex,
        .match_case = options.match_case,
        .regex = options.regex,
    }, diagnostic);
    errdefer finder.deinit();

    const root = try allocator.dupe(u8, options.path);
    errdefer allocator.free(root);
    var filters: std.ArrayList([]u8) = .empty;
    errdefer {
        for (filters.items) |f| allocator.free(f);
        filters.deinit(allocator);
    }
    var parts = std.mem.splitScalar(u8, options.filter, ';');
    while (parts.next()) |part| try filters.append(allocator, try allocator.dupe(u8, part));
    return .{
        .finder = finder,
        .root = root,
        .filters = try filters.toOwnedSlice(allocator),
        .sub_dirs = options.sub_dirs,
    };
}

fn freeJob(allocator: Allocator, job: *Job) void {
    job.finder.deinit();
    allocator.free(job.root);
    for (job.filters) |f| allocator.free(f);
    allocator.free(job.filters);
    job.last_file.deinit(allocator);
    var keys = job.visited.keyIterator();
    while (keys.next()) |key| allocator.free(key.*);
    job.visited.deinit(allocator);
}

/// Asks the task to stop and waits for it (FindThread::stop).
pub fn stop(self: *FileSearch) void {
    if (self.task == null) return;
    self.canceled.store(true, .release);
    self.task.?.await(self.io);
    self.task = null;
    freeJob(self.allocator, &self.job);
    self.running = false;
}

pub const Progress = struct {
    finished: bool,
    stopped_at_limit: bool,
};

/// Moves new results into `files` and `matches` (taking ownership); returns
/// null while there is no search.
pub fn poll(self: *FileSearch, files: *std.ArrayList([]u8), matches: *std.ArrayList(Match)) Allocator.Error!?Progress {
    if (!self.running) return null;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try files.ensureUnusedCapacity(self.allocator, self.pending_files.items.len);
    try matches.ensureUnusedCapacity(self.allocator, self.pending.items.len);
    files.appendSliceAssumeCapacity(self.pending_files.items);
    matches.appendSliceAssumeCapacity(self.pending.items);
    self.pending_files.clearRetainingCapacity();
    self.pending.clearRetainingCapacity();
    const progress: Progress = .{ .finished = self.finished, .stopped_at_limit = self.stopped_at_limit };
    if (self.finished) {
        self.mutex.unlock(self.io);
        self.task.?.await(self.io);
        self.mutex.lockUncancelable(self.io);
        self.task = null;
        freeJob(self.allocator, &self.job);
        self.running = false;
    }
    return progress;
}

fn run(self: *FileSearch) void {
    self.walk(self.job.root);
    self.mutex.lockUncancelable(self.io);
    self.finished = true;
    self.mutex.unlock(self.io);
    self.waker.wake(self.waker.context);
}

fn isCanceled(self: *FileSearch) bool {
    return self.canceled.load(.acquire);
}

const Entry = struct {
    name: []u8,

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.ascii.lessThanIgnoreCase(a.name, b.name);
    }
};

/// FindThread::findDir.
fn walk(self: *FileSearch, path: []const u8) void {
    const allocator = self.allocator;
    const io = self.io;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    if (!self.markVisited(dir)) return;

    var files: std.ArrayList(Entry) = .empty;
    var dirs: std.ArrayList(Entry) = .empty;
    defer {
        for (files.items) |e| allocator.free(e.name);
        for (dirs.items) |e| allocator.free(e.name);
        files.deinit(allocator);
        dirs.deinit(allocator);
    }

    var iterator = dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const kind: enum { file, dir, other } = switch (entry.kind) {
            .file => .file,
            .directory => .dir,
            .sym_link => link: {
                const target = dir.statFile(io, entry.name, .{}) catch break :link .other;
                break :link if (target.kind == .directory) .dir else .other;
            },
            .unknown => unknown: {
                const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch break :unknown .other;
                break :unknown switch (stat.kind) {
                    .file => .file,
                    .directory => .dir,
                    else => .other,
                };
            },
            else => .other,
        };
        switch (kind) {
            .file => if (self.matchesFilter(entry.name)) {
                const name = allocator.dupe(u8, entry.name) catch return;
                files.append(allocator, .{ .name = name }) catch {
                    allocator.free(name);
                    return;
                };
            },
            .dir => if (self.job.sub_dirs) {
                const name = allocator.dupe(u8, entry.name) catch return;
                dirs.append(allocator, .{ .name = name }) catch {
                    allocator.free(name);
                    return;
                };
            },
            .other => {},
        }
    }
    std.mem.sort(Entry, files.items, {}, Entry.lessThan);
    std.mem.sort(Entry, dirs.items, {}, Entry.lessThan);

    for (files.items) |file| {
        const file_path = std.fs.path.join(allocator, &.{ path, file.name }) catch return;
        defer allocator.free(file_path);
        self.searchFile(file_path);
        if (self.isCanceled()) return;
    }
    for (dirs.items) |sub| {
        const sub_path = std.fs.path.join(allocator, &.{ path, sub.name }) catch return;
        defer allocator.free(sub_path);
        self.walk(sub_path);
        if (self.isCanceled()) return;
    }
}

/// Records the directory's real path; false if it was already visited.
fn markVisited(self: *FileSearch, dir: Io.Dir) bool {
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

fn matchesFilter(self: *FileSearch, name: []const u8) bool {
    for (self.job.filters) |filter| {
        if (wildcardMatch(filter, name)) return true;
    }
    return false;
}

/// FindThread::findFile.
fn searchFile(self: *FileSearch, path: []const u8) void {
    const io = self.io;
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return;
    defer file.close(io);

    var head: [32]u8 = undefined;
    const head_len = file.readPositionalAll(io, &head, 0) catch return;
    if (hasBinaryData(head[0..head_len])) return;

    const size = file.length(io) catch return;
    if (size > max_file_size) return;
    const data = self.allocator.alloc(u8, @intCast(size)) catch return;
    defer self.allocator.free(data);
    const len = file.readPositionalAll(io, data, 0) catch return;

    var lines = LineIterator{ .data = data[0..len] };
    var line_number: usize = 1;
    while (lines.next()) |line| : (line_number += 1) {
        var pos: isize = 0;
        while (self.job.finder.findInLine(line, pos, false) catch return) |span| {
            if (!self.emit(path, line_number, line, span)) return;
            pos = @intCast(span.end);
        }
        if (line_number % 1024 == 0 and self.isCanceled()) return;
    }
}

/// Queues one result; false when the search should stop.
fn emit(self: *FileSearch, path: []const u8, line_number: usize, line: []const u8, span: search.Span) bool {
    const allocator = self.allocator;
    const text = allocator.dupe(u8, line) catch return false;
    var path_copy: ?[]u8 = null;
    const new_file = self.job.files_announced == 0 or !std.mem.eql(u8, self.job.last_file.items, path);
    if (new_file) {
        path_copy = allocator.dupe(u8, path) catch {
            allocator.free(text);
            return false;
        };
        self.job.last_file.clearRetainingCapacity();
        self.job.last_file.appendSlice(allocator, path) catch {
            allocator.free(text);
            allocator.free(path_copy.?);
            return false;
        };
    }

    self.mutex.lockUncancelable(self.io);
    const was_empty = self.pending.items.len == 0;
    var ok = true;
    if (path_copy) |p| {
        self.pending_files.append(allocator, p) catch {
            allocator.free(p);
            ok = false;
        };
        if (ok) self.job.files_announced += 1;
    }
    if (ok) {
        self.pending.append(allocator, .{
            .file = self.job.files_announced - 1,
            .line = line_number,
            .column = span.start,
            .len = span.end - span.start,
            .text = text,
        }) catch {
            ok = false;
        };
    }
    if (!ok) allocator.free(text);
    self.job.match_count += 1;
    if (self.job.match_count >= max_matches) {
        self.stopped_at_limit = true;
        self.canceled.store(true, .release);
        ok = false;
    }
    self.mutex.unlock(self.io);
    if (was_empty) self.waker.wake(self.waker.context);
    return ok;
}

/// HasBinaryData from LiteIDE's checkdata.h.
pub fn hasBinaryData(head: []const u8) bool {
    if (std.mem.startsWith(u8, head, "\xFE\xFF") or std.mem.startsWith(u8, head, "\xFF\xFE")) return true;
    for (head) |c| {
        if (c < 7 or (c > 13 and c < 26) or (c > 27 and c < 32)) return true;
    }
    return false;
}

/// QTextStream::readLine line ends.
const LineIterator = struct {
    data: []const u8,
    i: usize = 0,

    fn next(it: *LineIterator) ?[]const u8 {
        if (it.i >= it.data.len) return null;
        const line_start = it.i;
        while (it.i < it.data.len and it.data[it.i] != '\n' and it.data[it.i] != '\r') it.i += 1;
        const line = it.data[line_start..it.i];
        if (it.i < it.data.len) {
            if (it.data[it.i] == '\r' and it.i + 1 < it.data.len and it.data[it.i + 1] == '\n') it.i += 1;
            it.i += 1;
        }
        return line;
    }
};

/// QDir name filter matching (QRegExp wildcard syntax, case-insensitive):
/// `*`, `?` and `[...]` sets (with `!` or `^` to negate).
pub fn wildcardMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star_p: ?usize = null;
    var star_n: usize = 0;
    while (n < name.len) {
        if (p < pattern.len) {
            switch (pattern[p]) {
                '*' => {
                    star_p = p;
                    star_n = n;
                    p += 1;
                    continue;
                },
                '?' => {
                    p += 1;
                    n += charLen(name, n);
                    continue;
                },
                '[' => if (setMatch(pattern, p, name, n)) |next_p| {
                    p = next_p;
                    n += charLen(name, n);
                    continue;
                },
                else => if (std.ascii.toLower(pattern[p]) == std.ascii.toLower(name[n])) {
                    p += 1;
                    n += 1;
                    continue;
                },
            }
        }
        const sp = star_p orelse return false;
        p = sp + 1;
        star_n += charLen(name, star_n);
        n = star_n;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Matches the set at `pattern[p]` against the character at `name[n]`;
/// returns the index after the set, or null if it does not match or is not
/// a complete set.
fn setMatch(pattern: []const u8, p: usize, name: []const u8, n: usize) ?usize {
    var i = p + 1;
    var negate = false;
    if (i < pattern.len and (pattern[i] == '!' or pattern[i] == '^')) {
        negate = true;
        i += 1;
    }
    const c = std.ascii.toLower(name[n]);
    var hit = false;
    var first = true;
    while (i < pattern.len and (pattern[i] != ']' or first)) : (first = false) {
        const low = std.ascii.toLower(pattern[i]);
        if (i + 2 < pattern.len and pattern[i + 1] == '-' and pattern[i + 2] != ']') {
            const high = std.ascii.toLower(pattern[i + 2]);
            if (c >= low and c <= high) hit = true;
            i += 3;
        } else {
            if (c == low) hit = true;
            i += 1;
        }
    }
    if (i >= pattern.len) return null;
    return if (hit != negate) i + 1 else null;
}

fn charLen(text: []const u8, i: usize) usize {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return 1;
    return if (i + len <= text.len) len else 1;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "wildcard filters follow QDir" {
    try testing.expect(wildcardMatch("*.zig", "main.zig"));
    try testing.expect(wildcardMatch("*.ZIG", "main.zig"));
    try testing.expect(!wildcardMatch("*.zig", "main.zig.orig"));
    try testing.expect(wildcardMatch("*", "anything"));
    try testing.expect(wildcardMatch("a?c", "abc"));
    try testing.expect(wildcardMatch("[ab]*.c", "b1.c"));
    try testing.expect(!wildcardMatch("[!ab]*.c", "b1.c"));
    try testing.expect(!wildcardMatch("", "x"));
}

test "binary data and line ends" {
    try testing.expect(hasBinaryData("ab\x00c"));
    try testing.expect(hasBinaryData("\xFF\xFEa"));
    try testing.expect(!hasBinaryData("tab\tand\r\nlines\x1b["));

    var it = LineIterator{ .data = "a\r\nb\rc\n\nd" };
    for ([_][]const u8{ "a", "b", "c", "", "d" }) |expected| try testing.expectEqualStrings(expected, it.next().?);
    try testing.expect(it.next() == null);
}

test "search walks files before subdirectories and skips hidden and binary files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.createDirPath(io, ".hidden");
    try tmp.dir.writeFile(io, .{ .sub_path = "B.zig", .data = "foo\nfoo_x foo\r\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "no\nxfoo foo" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "foo" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin.zig", .data = "foo\x00" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/d.zig", .data = "Foo" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".hidden/e.zig", .data = "foo" });

    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];

    var fs: FileSearch = .init(testing.allocator, io);
    defer fs.deinit();
    var diagnostic: Regex.Diagnostic = .{};
    try fs.start(.{ .text = "foo", .path = root, .filter = "*.zig", .match_word = true, .match_case = false, .regex = false, .sub_dirs = true }, &diagnostic);

    var files: std.ArrayList([]u8) = .empty;
    var matches: std.ArrayList(Match) = .empty;
    defer {
        for (files.items) |f| testing.allocator.free(f);
        files.deinit(testing.allocator);
        for (matches.items) |m| testing.allocator.free(m.text);
        matches.deinit(testing.allocator);
    }
    while (true) {
        const progress = (try fs.poll(&files, &matches)).?;
        if (progress.finished) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }

    try testing.expectEqual(3, files.items.len);
    try testing.expect(std.mem.endsWith(u8, files.items[0], "a.zig"));
    try testing.expect(std.mem.endsWith(u8, files.items[1], "B.zig"));
    try testing.expect(std.mem.endsWith(u8, files.items[2], "d.zig"));
    // a.zig: "xfoo" is not a whole word. B.zig: "foo_x" is (Qt counts only
    // letters and digits), so line 2 has two matches.
    const Expected = struct { file: usize, line: usize, column: usize };
    const expected = [_]Expected{
        .{ .file = 0, .line = 2, .column = 5 },
        .{ .file = 1, .line = 1, .column = 0 },
        .{ .file = 1, .line = 2, .column = 0 },
        .{ .file = 1, .line = 2, .column = 6 },
        .{ .file = 2, .line = 1, .column = 0 },
    };
    try testing.expectEqual(expected.len, matches.items.len);
    for (expected, matches.items) |e, m| {
        try testing.expectEqual(e.file, m.file);
        try testing.expectEqual(e.line, m.line);
        try testing.expectEqual(e.column, m.column);
    }
}
