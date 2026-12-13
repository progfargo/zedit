//! Writing a buffer back to disk without losing data or file metadata.
//!
//! - Symlinks are resolved and their target is written.
//! - Normally the text goes to a temporary file in the same directory, which
//!   is synced and then renamed over the target. A crash or a full disk never
//!   leaves a truncated file. The temporary file gets the target's owner and
//!   permissions first.
//! - If replacing the file would lose something (it has other hard links,
//!   its owner cannot be reproduced, or the directory is not writable), the
//!   file is overwritten in place instead.

const std = @import("std");
const builtin = @import("builtin");
const Rope = @import("Rope.zig");
const Allocator = std.mem.Allocator;

pub fn save(io: std.Io, gpa: Allocator, path: []const u8, rope: Rope) !void {
    const cwd = std.Io.Dir.cwd();

    const real_path = cwd.realPathFileAlloc(io, path, gpa) catch |err| switch (err) {
        // New file, or a symlink whose target does not exist yet: creating
        // through the path creates the target.
        error.FileNotFound => return overwrite(io, path, rope),
        else => |e| return e,
    };
    defer gpa.free(real_path);

    const stat = try cwd.statFile(io, real_path, .{});
    if (stat.nlink > 1) return overwrite(io, real_path, rope);

    const owner = try ownerOf(real_path);
    replace(io, real_path, rope, stat.permissions, owner) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.OwnerNotPreserved => return overwrite(io, real_path, rope),
        else => |e| return e,
    };
}

fn replace(io: std.Io, path: []const u8, rope: Rope, permissions: std.Io.File.Permissions, owner: ?Owner) !void {
    var atomic_file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic_file.deinit(io);

    if (owner) |o| {
        if (!setOwner(atomic_file.file, o)) return error.OwnerNotPreserved;
    }
    // After chown (which clears set-user-ID bits), and explicitly rather than
    // at creation time, where the umask would apply.
    try atomic_file.file.setPermissions(io, permissions);

    try writeRope(io, atomic_file.file, rope);
    try atomic_file.file.sync(io);
    try atomic_file.replace(io);
}

fn overwrite(io: std.Io, path: []const u8, rope: Rope) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try writeRope(io, file, rope);
    try file.sync(io);
}

fn writeRope(io: std.Io, file: std.Io.File, rope: Rope) !void {
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    // The generic error.WriteFailed hides the cause; the file writer keeps it.
    rope.writeTo(&writer.interface) catch return writer.err.?;
    writer.interface.flush() catch return writer.err.?;
}

const Owner = struct { uid: u32, gid: u32 };

/// Owner of the file, or null on systems without POSIX ownership.
fn ownerOf(path: [:0]const u8) !?Owner {
    switch (builtin.os.tag) {
        .windows, .wasi => return null,
        .linux => {
            const linux = std.os.linux;
            var stx: linux.Statx = undefined;
            const rc = linux.statx(linux.AT.FDCWD, path.ptr, 0, .{ .UID = true, .GID = true }, &stx);
            if (linux.errno(rc) != .SUCCESS) return error.StatFailed;
            return .{ .uid = stx.uid, .gid = stx.gid };
        },
        else => {
            if (!builtin.link_libc) return null;
            var st: std.c.Stat = undefined;
            if (std.c.fstatat(std.c.AT.FDCWD, path.ptr, &st, 0) != 0) return error.StatFailed;
            return .{ .uid = st.uid, .gid = st.gid };
        },
    }
}

fn setOwner(file: std.Io.File, owner: Owner) bool {
    switch (builtin.os.tag) {
        .windows, .wasi => unreachable,
        .linux => {
            const linux = std.os.linux;
            return linux.errno(linux.fchown(file.handle, owner.uid, owner.gid)) == .SUCCESS;
        },
        else => {
            if (!builtin.link_libc) unreachable;
            return std.c.fchown(file.handle, owner.uid, owner.gid) == 0;
        },
    }
}
