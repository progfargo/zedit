//! Runs `zig build` steps as a child process without blocking the UI.
//!
//! A background task reads the child's output into `pending` and records the
//! exit status; the UI thread collects both with `poll`. The task never waits
//! on the UI: it appends under a mutex and calls `waker` to make the main loop
//! poll soon.
//!
//! On POSIX, stdout and stderr share one pipe so their interleaving is kept,
//! and the child runs in its own process group so stopping it also stops the
//! programs it started (e.g. the executable of `zig build run`).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const File = std.Io.File;
const Child = std.process.Child;

const BuildRunner = @This();

pub const Command = enum {
    build,
    run,
    @"test",

    pub fn argv(command: Command) []const []const u8 {
        return switch (command) {
            .build => &.{ "zig", "build" },
            .run => &.{ "zig", "build", "run" },
            .@"test" => &.{ "zig", "build", "test" },
        };
    }
};

pub const Result = union(enum) {
    term: Child.Term,
    wait_failed: Child.WaitError,
};

pub const Waker = struct {
    context: ?*anyopaque = null,
    wake: *const fn (?*anyopaque) void = noWake,

    fn noWake(_: ?*anyopaque) void {}
};

allocator: Allocator,
io: std.Io,
waker: Waker = .{},

/// True from `start` until `poll` has returned the result.
running: bool = false,
child: Child = undefined,
/// Copied at spawn time so `stop` never reads `child`, which the task owns.
process_id: Child.Id = undefined,
/// Owned by the UI thread; null when closed.
stdin: ?File = null,
task: ?std.Io.Future(void) = null,
/// Runs the stop sequence; see `stop`.
stop_task: ?std.Io.Future(void) = null,

/// Shared with the task; guarded by `mutex`.
mutex: std.Io.Mutex = .init,
pending: std.ArrayList(u8) = .empty,
result: ?Result = null,
/// Output dropped because memory ran out.
lost_bytes: usize = 0,

pub fn init(allocator: Allocator, io: std.Io) BuildRunner {
    return .{ .allocator = allocator, .io = io };
}

pub fn deinit(self: *BuildRunner) void {
    self.shutdown();
    self.pending.deinit(self.allocator);
    self.* = undefined;
}

/// Kills a running child and joins the task. Idempotent.
pub fn shutdown(self: *BuildRunner) void {
    if (!self.running) return;
    self.cancelStop();
    self.signal(.KILL);
    // Cancel rather than await: a grandchild outside the process group could
    // keep the pipe open indefinitely.
    if (self.task) |*task| task.cancel(self.io);
    self.task = null;
    self.closeInput();
    self.running = false;
}

/// Starts `zig build` with the given step in `cwd`.
pub fn start(self: *BuildRunner, command: Command, cwd: []const u8) !void {
    std.debug.assert(!self.running);
    const io = self.io;

    var outputs: [2]?File = .{ null, null };
    switch (builtin.os.tag) {
        .windows => {
            self.child = try std.process.spawn(io, .{
                .argv = command.argv(),
                .cwd = .{ .path = cwd },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .pipe,
            });
            outputs = .{ self.child.stdout, self.child.stderr };
            self.child.stdout = null;
            self.child.stderr = null;
        },
        else => {
            const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
            const read_end: File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
            const write_end: File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
            errdefer read_end.close(io);
            // The child gets its own copies; the parent's write end must be
            // closed or reading would never reach end of file.
            defer write_end.close(io);

            self.child = try std.process.spawn(io, .{
                .argv = command.argv(),
                .cwd = .{ .path = cwd },
                .stdin = .pipe,
                .stdout = .{ .file = write_end },
                .stderr = .{ .file = write_end },
                .pgid = 0,
            });
            outputs = .{ read_end, null };
        },
    }

    self.process_id = self.child.id.?;
    self.stdin = self.child.stdin;
    self.child.stdin = null;
    self.pending.clearRetainingCapacity();
    self.result = null;
    self.lost_bytes = 0;

    self.task = io.concurrent(runTask, .{ self, outputs }) catch |err| {
        for (outputs) |output| if (output) |file| file.close(io);
        self.closeInput();
        self.child.kill(io);
        return err;
    };
    self.running = true;
}

/// Stops the child the way LiteIDE does: SIGINT; if it is still running
/// 200 ms later, SIGTERM; 100 ms after that, SIGKILL. On Windows the process
/// is terminated at once. Returns false if a stop is already in progress.
pub fn stop(self: *BuildRunner) !bool {
    if (!self.running or self.stop_task != null) return false;
    if (builtin.os.tag == .windows) {
        self.signal(.KILL);
        return true;
    }
    self.stop_task = try self.io.concurrent(stopSequence, .{self});
    return true;
}

pub fn stopping(self: BuildRunner) bool {
    return self.stop_task != null;
}

fn stopSequence(self: *BuildRunner) void {
    const steps = [_]struct { Signal, i64 }{ .{ .INT, 200 }, .{ .TERM, 100 }, .{ .KILL, 0 } };
    for (steps) |step| {
        if (self.finished()) return;
        self.signal(step[0]);
        if (step[1] > 0) self.io.sleep(.fromMilliseconds(step[1]), .awake) catch return;
    }
}

fn cancelStop(self: *BuildRunner) void {
    if (self.stop_task) |*task| task.cancel(self.io);
    self.stop_task = null;
}

fn finished(self: *BuildRunner) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.result != null;
}

const Signal = enum { INT, TERM, KILL };

fn signal(self: *BuildRunner, sig: Signal) void {
    switch (builtin.os.tag) {
        .windows => {
            const windows = std.os.windows;
            _ = windows.ntdll.NtTerminateProcess(self.process_id, @fromBackingInt(1));
        },
        else => {
            const posix_signal: std.posix.SIG = switch (sig) {
                .INT => .INT,
                .TERM => .TERM,
                .KILL => .KILL,
            };
            // A negative id signals the whole process group.
            std.posix.kill(-self.process_id, posix_signal) catch {};
        },
    }
}

/// Moves new output to `out`. Returns the result once the child has exited
/// and all of its output has been collected.
pub fn poll(self: *BuildRunner, out: *std.ArrayList(u8)) Allocator.Error!?Result {
    if (!self.running) return null;

    self.mutex.lockUncancelable(self.io);
    const result = self.result;
    const lost_bytes = self.lost_bytes;
    out.appendSlice(self.allocator, self.pending.items) catch |err| {
        self.mutex.unlock(self.io);
        return err;
    };
    self.pending.clearRetainingCapacity();
    self.lost_bytes = 0;
    self.mutex.unlock(self.io);

    if (lost_bytes > 0) {
        try out.print(self.allocator, "\n[zedit: {d} bytes of output lost: out of memory]\n", .{lost_bytes});
    }

    if (result == null) return null;
    self.task.?.await(self.io);
    self.task = null;
    self.cancelStop();
    self.closeInput();
    self.running = false;
    return result;
}

pub fn writeInput(self: *BuildRunner, bytes: []const u8) !void {
    const stdin = self.stdin orelse return error.InputClosed;
    try stdin.writeStreamingAll(self.io, bytes);
}

/// Closes the child's stdin, which programs read as end of input.
pub fn closeInput(self: *BuildRunner) void {
    if (self.stdin) |stdin| stdin.close(self.io);
    self.stdin = null;
}

fn runTask(self: *BuildRunner, outputs: [2]?File) void {
    const io = self.io;
    var second_reader: ?std.Io.Future(void) = null;
    if (outputs[1]) |second| {
        second_reader = io.concurrent(readAll, .{ self, second }) catch null;
    }
    if (outputs[0]) |first| self.readAll(first);
    if (second_reader) |*reader| {
        reader.await(io);
    } else if (outputs[1]) |second| {
        self.readAll(second);
    }
    for (outputs) |output| if (output) |file| file.close(io);

    const result: Result = if (self.child.wait(io)) |term| .{ .term = term } else |err| .{ .wait_failed = err };

    self.mutex.lockUncancelable(io);
    self.result = result;
    self.mutex.unlock(io);
    self.waker.wake(self.waker.context);
}

fn readAll(self: *BuildRunner, file: File) void {
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        const n = file.readStreaming(self.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream, error.Canceled => return,
            else => {
                self.appendPending("\n[zedit: reading output failed]\n");
                return;
            },
        };
        if (n == 0) continue;
        self.appendPending(buffer[0..n]);
    }
}

fn appendPending(self: *BuildRunner, bytes: []const u8) void {
    self.mutex.lockUncancelable(self.io);
    self.pending.appendSlice(self.allocator, bytes) catch {
        self.lost_bytes += bytes.len;
    };
    self.mutex.unlock(self.io);
    self.waker.wake(self.waker.context);
}
