//! The folder view's file operations (BaseFolderView, MultiFolderView and
//! FileUtil): creating, renaming, deleting, moving to the trash and
//! copying files and folders.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const cwd = Io.Dir.cwd;

pub const CreateError = error{AlreadyExists} || Allocator.Error || Io.File.OpenError || Io.Dir.CreateDirPathError;

/// CreateFileDialog's Create: an empty file `name` in `dir`.
pub fn createFile(allocator: Allocator, io: Io, dir: []const u8, name: []const u8) CreateError![]u8 {
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    errdefer allocator.free(path);
    if (exists(io, path)) return error.AlreadyExists;
    const file = try cwd().createFile(io, path, .{ .exclusive = true });
    file.close(io);
    return path;
}

/// CreateDirDialog's Create: QDir::mkpath, so `name` may hold several
/// levels. A folder of that name is reported; a file of that name makes
/// the creation fail.
pub fn createFolder(allocator: Allocator, io: Io, dir: []const u8, name: []const u8) CreateError![]u8 {
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    errdefer allocator.free(path);
    if (cwd().statFile(io, path, .{})) |stat| {
        if (stat.kind == .directory) return error.AlreadyExists;
    } else |_| {}
    try cwd().createDirPath(io, path);
    return path;
}

pub const RenameError = Allocator.Error || Io.Dir.RenamePreserveError;

/// QFile::rename and QDir::rename: `path` gets the name `new_name` in the
/// same folder; an existing file of that name is not replaced. Returns the
/// new path.
pub fn rename(allocator: Allocator, io: Io, path: []const u8, new_name: []const u8) RenameError![]u8 {
    const dir = std.fs.path.dirname(path) orelse ".";
    const new_path = try std.fs.path.join(allocator, &.{ dir, new_name });
    errdefer allocator.free(new_path);
    try cwd().renamePreserve(path, cwd(), new_path, io);
    return new_path;
}

pub fn exists(io: Io, path: []const u8) bool {
    _ = cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// QFileInfo::baseName: the name up to its first '.'.
pub fn baseName(name: []const u8) []const u8 {
    return name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
}

/// QFileInfo::completeSuffix: the name after its first '.'.
pub fn completeSuffix(name: []const u8) []const u8 {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return "";
    return name[dot + 1 ..];
}

// ---------------------------------------------------------------------------
// The trash (FileUtil's Trash, after the freedesktop.org specification)
// ---------------------------------------------------------------------------

pub const Trash = struct {
    files: []u8,
    info: []u8,

    pub fn deinit(trash: Trash, allocator: Allocator) void {
        allocator.free(trash.files);
        allocator.free(trash.info);
    }
};

/// Trash::init: `$XDG_DATA_HOME/Trash`, `~/.local/share/Trash` or
/// `~/.trash`, the first that exists; usable when it has its `files` and
/// `info` folders.
pub fn findTrash(allocator: Allocator, io: Io, data_home: ?[]const u8, home: ?[]const u8) Allocator.Error!?Trash {
    var candidates: [3]?[]u8 = .{ null, null, null };
    defer for (candidates) |c| if (c) |path| allocator.free(path);
    if (data_home) |dir| candidates[0] = try std.fs.path.join(allocator, &.{ dir, "Trash" });
    if (home) |dir| {
        candidates[1] = try std.fs.path.join(allocator, &.{ dir, ".local/share/Trash" });
        candidates[2] = try std.fs.path.join(allocator, &.{ dir, ".trash" });
    }
    for (candidates) |candidate| {
        const path = candidate orelse continue;
        const stat = cwd().statFile(io, path, .{}) catch continue;
        if (stat.kind != .directory) continue;
        const files = try std.fs.path.join(allocator, &.{ path, "files" });
        errdefer allocator.free(files);
        const info = try std.fs.path.join(allocator, &.{ path, "info" });
        errdefer allocator.free(info);
        if (!isDir(io, files) or !isDir(io, info)) {
            allocator.free(files);
            allocator.free(info);
            return null;
        }
        return .{ .files = files, .info = info };
    }
    return null;
}

fn isDir(io: Io, path: []const u8) bool {
    const stat = cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

pub const TrashError = error{NotFound} || Allocator.Error || Io.Dir.RealPathFileAllocError || Io.Dir.RenamePreserveError ||
    Io.File.OpenError || Io.File.Writer.Error;

/// Trash::moveToTrash: moves `path` into the trash's `files` folder under
/// its name, numbered "name.2.ext", "name.3.ext" and so on while taken, and
/// writes the `.trashinfo` file with the original path and `local_time`
/// ("yyyy-MM-ddThh:mm:ss").
pub fn moveToTrash(allocator: Allocator, io: Io, trash: Trash, path: []const u8, local_time: []const u8) TrashError!void {
    if (!exists(io, path)) return error.NotFound;
    // QFileInfo::absoluteFilePath, without resolving a link at the end.
    const dir = std.fs.path.dirname(path) orelse ".";
    const real_dir = try cwd().realPathFileAlloc(io, dir, allocator);
    defer allocator.free(real_dir);
    const name = std.fs.path.basename(path);
    const absolute = try std.fs.path.join(allocator, &.{ real_dir, name });
    defer allocator.free(absolute);

    var trash_name: std.ArrayList(u8) = .empty;
    defer trash_name.deinit(allocator);
    try trash_name.appendSlice(allocator, name);
    var number: usize = 1;
    while (true) {
        const info_path = try infoPath(allocator, trash, trash_name.items);
        defer allocator.free(info_path);
        const file_path = try std.fs.path.join(allocator, &.{ trash.files, trash_name.items });
        defer allocator.free(file_path);
        if (!exists(io, info_path) and !exists(io, file_path)) {
            try cwd().renamePreserve(path, cwd(), file_path, io);
            var info: std.ArrayList(u8) = .empty;
            defer info.deinit(allocator);
            try info.appendSlice(allocator, "[Trash Info]\nPath=");
            try appendPercentEncoded(allocator, &info, absolute);
            try info.print(allocator, "\nDeletionDate={s}\n", .{local_time});
            var file = try cwd().createFile(io, info_path, .{});
            defer file.close(io);
            try file.writeStreamingAll(io, info.items);
            return;
        }
        number += 1;
        trash_name.clearRetainingCapacity();
        try trash_name.print(allocator, "{s}.{d}", .{ baseName(name), number });
        const suffix = completeSuffix(name);
        if (suffix.len > 0) try trash_name.print(allocator, ".{s}", .{suffix});
    }
}

fn infoPath(allocator: Allocator, trash: Trash, name: []const u8) Allocator.Error![]u8 {
    const file_name = try std.fmt.allocPrint(allocator, "{s}.trashinfo", .{name});
    defer allocator.free(file_name);
    return std.fs.path.join(allocator, &.{ trash.info, file_name });
}

/// The specification's Path key: a path with the bytes a URL may not hold
/// as they are written as %XX.
fn appendPercentEncoded(allocator: Allocator, out: *std.ArrayList(u8), path: []const u8) Allocator.Error!void {
    for (path) |c| {
        const plain = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/-_.~!$&'()*+,;=:@", c) != null;
        if (plain) try out.append(allocator, c) else try out.print(allocator, "%{X:0>2}", .{c});
    }
}

/// QDateTime::currentDateTime().toString("yyyy-MM-ddThh:mm:ss") for the
/// local time zone, from `TZ` or `/etc/localtime`; UTC if neither can be
/// read.
pub fn localTimeString(allocator: Allocator, io: Io, tz_env: ?[]const u8, now_seconds: i64) Allocator.Error![]u8 {
    const offset = localOffset(allocator, io, tz_env, now_seconds);
    const local: u64 = @intCast(@max(0, now_seconds + offset));
    const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = local };
    const day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    const time = epoch_seconds.getDaySeconds();
    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
        day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
    });
}

/// The UTC offset in seconds at `now_seconds`: the time type of the last
/// transition before it in the zone file.
fn localOffset(allocator: Allocator, io: Io, tz_env: ?[]const u8, now_seconds: i64) i32 {
    var zone_path: []const u8 = "/etc/localtime";
    var joined: ?[]u8 = null;
    defer if (joined) |p| allocator.free(p);
    if (tz_env) |value| {
        // TZ=":Europe/Istanbul" or "Europe/Istanbul" names a zone file;
        // POSIX rule strings are not read.
        const name = if (std.mem.startsWith(u8, value, ":")) value[1..] else value;
        if (name.len == 0) return 0;
        if (std.fs.path.isAbsolute(name)) {
            zone_path = name;
        } else {
            joined = std.fs.path.join(allocator, &.{ "/usr/share/zoneinfo", name }) catch return 0;
            zone_path = joined.?;
        }
    }
    const bytes = cwd().readFileAlloc(io, zone_path, allocator, .limited(1 << 20)) catch return 0;
    defer allocator.free(bytes);
    var reader: Io.Reader = .fixed(bytes);
    var tz = std.tz.Tz.parse(allocator, &reader) catch return 0;
    defer tz.deinit();
    var offset: i32 = if (tz.timetypes.len > 0) tz.timetypes[0].offset else 0;
    for (tz.transitions) |transition| {
        if (transition.ts > now_seconds) break;
        offset = transition.timetype.offset;
    }
    return offset;
}

// ---------------------------------------------------------------------------
// Copying (BaseFolderView::pasteFile and copy_dir)
// ---------------------------------------------------------------------------

/// QFile::copy: fails if `dest` exists.
pub fn copyFile(io: Io, source: []const u8, dest: []const u8) Io.Dir.CopyFileError!void {
    try cwd().copyFile(source, cwd(), dest, io, .{ .replace = false });
}

pub const CopyTreeError = Allocator.Error || Io.Dir.OpenError || Io.Dir.Iterator.Error || Io.Dir.CreateDirError;

/// copy_dir: makes `dest_parent/name` (keeping it if it exists) and copies
/// `source`'s files and folders into it. Links to files are skipped and
/// links to folders followed, as QFileInfo sees them. A file that cannot
/// be copied is passed to `report` and the copy goes on.
pub fn copyTree(
    allocator: Allocator,
    io: Io,
    source: []const u8,
    dest_parent: []const u8,
    name: []const u8,
    context: anytype,
    comptime report: fn (@TypeOf(context), []const u8, []const u8) void,
) CopyTreeError!void {
    const dest = try std.fs.path.join(allocator, &.{ dest_parent, name });
    defer allocator.free(dest);
    cwd().createDir(io, dest, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => |e| return e,
    };
    var dir = try cwd().openDir(io, source, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        const from = try std.fs.path.join(allocator, &.{ source, entry.name });
        defer allocator.free(from);
        const kind: enum { file, dir, skip } = switch (entry.kind) {
            .directory => .dir,
            .sym_link => if (isDir(io, from)) .dir else .skip,
            .file => .file,
            else => .skip,
        };
        switch (kind) {
            .file => {
                const to = try std.fs.path.join(allocator, &.{ dest, entry.name });
                defer allocator.free(to);
                copyFile(io, from, to) catch report(context, from, dest);
            },
            .dir => copyTree(allocator, io, from, dest, entry.name, context, report) catch report(context, from, dest),
            .skip => {},
        }
    }
}

/// The name a pasted copy gets next to its original: "name copy.ext",
/// then "name copy 1.ext", "name copy 2.ext" and so on.
pub fn copyName(allocator: Allocator, io: Io, dir: []const u8, name: []const u8) Allocator.Error![]u8 {
    var number: usize = 0;
    while (true) : (number += 1) {
        const candidate = try numberedName(allocator, name, " copy", number);
        const path = try std.fs.path.join(allocator, &.{ dir, candidate });
        defer allocator.free(path);
        if (!exists(io, path)) return candidate;
        allocator.free(candidate);
    }
}

/// Keep Both: the first free name of "name.ext", "name 1.ext", "name 2.ext"
/// and so on.
pub fn keepBothName(allocator: Allocator, io: Io, dir: []const u8, name: []const u8) Allocator.Error![]u8 {
    var number: usize = 0;
    while (true) : (number += 1) {
        const candidate = try numberedName(allocator, name, "", number);
        const path = try std.fs.path.join(allocator, &.{ dir, candidate });
        defer allocator.free(path);
        if (!exists(io, path)) return candidate;
        allocator.free(candidate);
    }
}

fn numberedName(allocator: Allocator, name: []const u8, infix: []const u8, number: usize) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, baseName(name));
    try out.appendSlice(allocator, infix);
    if (number > 0) try out.print(allocator, " {d}", .{number});
    const suffix = completeSuffix(name);
    if (suffix.len > 0) try out.print(allocator, ".{s}", .{suffix});
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn tmpPath(tmp: testing.TmpDir, sub: []const u8) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, sub });
}

test "files and folders are created, renamed and refused when taken" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const dir = try tmpPath(tmp, "");
    defer testing.allocator.free(dir);

    const file = try createFile(testing.allocator, io, dir, "a.zig");
    defer testing.allocator.free(file);
    try testing.expectError(error.AlreadyExists, createFile(testing.allocator, io, dir, "a.zig"));
    const folder = try createFolder(testing.allocator, io, dir, "x/y");
    defer testing.allocator.free(folder);
    try testing.expectError(error.AlreadyExists, createFolder(testing.allocator, io, dir, "x"));

    const renamed = try rename(testing.allocator, io, file, "b.zig");
    defer testing.allocator.free(renamed);
    try testing.expect(!exists(io, file));
    try testing.expect(exists(io, renamed));
    // An existing name is not replaced.
    const other = try createFile(testing.allocator, io, dir, "c.zig");
    defer testing.allocator.free(other);
    try testing.expectError(error.PathAlreadyExists, rename(testing.allocator, io, other, "b.zig"));
}

test "copies get free names and trees are copied" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const dir = try tmpPath(tmp, "");
    defer testing.allocator.free(dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "main.test.zig", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main copy.test.zig", .data = "x" });
    const name = try copyName(testing.allocator, io, dir, "main.test.zig");
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("main copy 1.test.zig", name);
    const both = try keepBothName(testing.allocator, io, dir, "main.test.zig");
    defer testing.allocator.free(both);
    try testing.expectEqualStrings("main 1.test.zig", both);

    try tmp.dir.createDirPath(io, "src/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/a.txt", .data = "abc" });
    const source = try tmpPath(tmp, "src");
    defer testing.allocator.free(source);
    const Report = struct {
        fn report(failures: *usize, _: []const u8, _: []const u8) void {
            failures.* += 1;
        }
    };
    var failures: usize = 0;
    try copyTree(testing.allocator, io, source, dir, "dst", &failures, Report.report);
    try testing.expectEqual(0, failures);
    const copied = try tmp.dir.readFileAlloc(io, "dst/sub/a.txt", testing.allocator, .limited(16));
    defer testing.allocator.free(copied);
    try testing.expectEqualStrings("abc", copied);
}

test "the trash takes numbered names and records the original path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "data/Trash/files");
    try tmp.dir.createDirPath(io, "data/Trash/info");
    const data = try tmpPath(tmp, "data");
    defer testing.allocator.free(data);
    const trash = (try findTrash(testing.allocator, io, data, null)).?;
    defer trash.deinit(testing.allocator);

    try tmp.dir.writeFile(io, .{ .sub_path = "a b.tar.gz", .data = "1" });
    const path = try tmpPath(tmp, "a b.tar.gz");
    defer testing.allocator.free(path);
    try moveToTrash(testing.allocator, io, trash, path, "2026-12-13T10:00:00");
    try tmp.dir.writeFile(io, .{ .sub_path = "a b.tar.gz", .data = "2" });
    try moveToTrash(testing.allocator, io, trash, path, "2026-12-13T10:00:01");
    try testing.expect(!exists(io, path));
    const second = try tmp.dir.readFileAlloc(io, "data/Trash/files/a b.2.tar.gz", testing.allocator, .limited(16));
    defer testing.allocator.free(second);
    try testing.expectEqualStrings("2", second);
    const info = try tmp.dir.readFileAlloc(io, "data/Trash/info/a b.2.tar.gz.trashinfo", testing.allocator, .limited(4096));
    defer testing.allocator.free(info);
    try testing.expect(std.mem.startsWith(u8, info, "[Trash Info]\nPath=/"));
    try testing.expect(std.mem.indexOf(u8, info, "/a%20b.tar.gz\nDeletionDate=2026-12-13T10:00:01\n") != null);
    try testing.expectEqual(null, try findTrash(testing.allocator, io, path, null));
}

test "local time is formatted as LiteIDE writes it" {
    const text = try localTimeString(testing.allocator, testing.io, "UTC", 1_765_620_000);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("2025-12-13T10:00:00", text);
}
