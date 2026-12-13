//! Undo history, following QTextDocument's undo stack (Qt 5.15
//! qtextdocument_p.cpp), which LiteIDE's editor uses:
//!
//! - A user action is one group and is undone as a whole.
//! - Plain typing, Backspace and Delete of single characters are not edit
//!   blocks in Qt; consecutive ones merge into one step when they are
//!   contiguous (QTextUndoCommand::tryMerge), unless the document was
//!   unmodified (just saved) when the new one was made.
//! - An action started with a cursor (QTextCursor::beginEditBlock) records
//!   the cursor position when its first change is elsewhere (CursorMoved),
//!   so undo puts the cursor back there.
//! - After undo or redo the cursor goes to the end of the last re-inserted
//!   text, or to where text was removed (undoRedo's editPos + editLength).
//! - The document is unmodified exactly when the history is at the state it
//!   had when last saved.

const std = @import("std");
const Allocator = std.mem.Allocator;

const UndoStack = @This();

pub const Change = struct {
    kind: Kind,
    pos: usize,
    /// Owned; empty for `cursor`.
    text: []u8,

    pub const Kind = enum { insert, remove, cursor };
};

const Group = struct {
    changes: std.ArrayList(Change) = .empty,
    /// A single plain change that later plain changes may merge into.
    mergeable: bool = false,

    fn deinit(group: *Group, allocator: Allocator) void {
        for (group.changes.items) |change| allocator.free(change.text);
        group.changes.deinit(allocator);
    }
};

pub const Mode = enum {
    /// Started by a cursor: records CursorMoved.
    cursor_block,
    /// Typing, Backspace, Delete and other plain cursor edits.
    plain,
};

allocator: Allocator,
groups: std.ArrayList(Group) = .empty,
/// Number of groups currently applied; groups past it can be redone.
state: usize = 0,
/// `state` when the document was last saved or opened; null when that state
/// can no longer be reached.
saved_state: ?usize = 0,

/// The group being recorded.
open: ?Group = null,
open_mode: Mode = .cursor_block,
open_cursor: usize = 0,

pub fn init(allocator: Allocator) UndoStack {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *UndoStack) void {
    self.clear();
    self.groups.deinit(self.allocator);
    self.* = undefined;
}

pub fn clear(self: *UndoStack) void {
    for (self.groups.items) |*group| group.deinit(self.allocator);
    self.groups.clearRetainingCapacity();
    if (self.open) |*group| group.deinit(self.allocator);
    self.open = null;
    self.state = 0;
    self.saved_state = 0;
}

pub fn isModified(self: UndoStack) bool {
    return self.saved_state != self.state;
}

pub fn markSaved(self: *UndoStack) void {
    self.saved_state = self.state;
}

pub fn canUndo(self: UndoStack) bool {
    return self.state > 0;
}

pub fn canRedo(self: UndoStack) bool {
    return self.state < self.groups.items.len;
}

/// Starts recording a user action with the cursor at `cursor`.
pub fn begin(self: *UndoStack, mode: Mode, cursor: usize) void {
    std.debug.assert(self.open == null);
    self.open = .{};
    self.open_mode = mode;
    self.open_cursor = cursor;
}

/// Changes the mode of the open action before its first change.
pub fn setMode(self: *UndoStack, mode: Mode) void {
    if (self.open) |group| {
        if (group.changes.items.len == 0) self.open_mode = mode;
    }
}

/// Makes room so that `record` cannot fail; call before changing the text.
pub fn reserve(self: *UndoStack) Allocator.Error!void {
    const group = &(self.open orelse return);
    try group.changes.ensureUnusedCapacity(self.allocator, 2);
}

/// Records a change already made to the text, taking ownership of `text`
/// (allocated with `allocator`). Needs a prior `reserve`.
pub fn record(self: *UndoStack, kind: Change.Kind, pos: usize, text: []u8) void {
    const group = &(self.open orelse {
        self.allocator.free(text);
        return;
    });
    if (group.changes.items.len == 0 and self.open_mode == .cursor_block and pos != self.open_cursor) {
        group.changes.appendAssumeCapacity(.{ .kind = .cursor, .pos = self.open_cursor, .text = &.{} });
    }
    group.changes.appendAssumeCapacity(.{ .kind = kind, .pos = pos, .text = text });
}

/// Finishes the open action and adds it to the history.
pub fn end(self: *UndoStack) Allocator.Error!void {
    var group = self.open orelse return;
    self.open = null;
    errdefer group.deinit(self.allocator);
    if (group.changes.items.len == 0) {
        group.deinit(self.allocator);
        return;
    }

    // New changes drop what could be redone.
    if (self.state < self.groups.items.len) {
        for (self.groups.items[self.state..]) |*old| old.deinit(self.allocator);
        self.groups.shrinkRetainingCapacity(self.state);
        if (self.saved_state) |saved| {
            if (saved > self.state) self.saved_state = null;
        }
    }

    group.mergeable = self.open_mode == .plain and group.changes.items.len == 1 and
        std.mem.indexOfScalar(u8, group.changes.items[0].text, '\n') == null;
    if (group.mergeable and self.state > 0 and self.isModified()) {
        const last = &self.groups.items[self.state - 1];
        if (last.mergeable and try merge(self.allocator, &last.changes.items[0], group.changes.items[0])) {
            // `merge` took over the text.
            group.changes.items[0].text = &.{};
            group.deinit(self.allocator);
            return;
        }
    }

    try self.groups.append(self.allocator, group);
    self.state += 1;
}

/// QTextUndoCommand::tryMerge for plain text.
fn merge(allocator: Allocator, last: *Change, next: Change) Allocator.Error!bool {
    if (last.kind != next.kind) return false;
    switch (last.kind) {
        .insert => if (next.pos == last.pos + last.text.len) {
            last.text = try concatOwned(allocator, last.text, next.text);
            return true;
        },
        .remove => {
            // Delete key: the next removal starts at the same place.
            if (next.pos == last.pos) {
                last.text = try concatOwned(allocator, last.text, next.text);
                return true;
            }
            // Backspace: the next removal ends where the last one started.
            if (next.pos + next.text.len == last.pos) {
                last.text = try concatOwned(allocator, next.text, last.text);
                last.pos = next.pos;
                return true;
            }
        },
        .cursor => {},
    }
    return false;
}

/// Joins `a` and `b` into a new allocation and frees whichever of them was
/// the old merged text.
fn concatOwned(allocator: Allocator, a: []u8, b: []u8) Allocator.Error![]u8 {
    const joined = try std.mem.concat(allocator, u8, &.{ a, b });
    allocator.free(a);
    allocator.free(b);
    return joined;
}

/// Text operations used by undo and redo.
pub fn Target(comptime Context: type) type {
    return struct {
        context: Context,
        insert: *const fn (Context, usize, []const u8) Allocator.Error!void,
        remove: *const fn (Context, usize, usize) Allocator.Error!void,
    };
}

/// Undoes the last group; returns the cursor position, or null if there was
/// nothing to undo.
pub fn undo(self: *UndoStack, comptime Context: type, target: Target(Context)) Allocator.Error!?usize {
    if (!self.canUndo()) return null;
    const group = &self.groups.items[self.state - 1];
    var cursor: CursorResult = .{};
    var i = group.changes.items.len;
    while (i > 0) {
        i -= 1;
        const change = group.changes.items[i];
        switch (change.kind) {
            .insert => {
                try target.remove(target.context, change.pos, change.pos + change.text.len);
                cursor.removed(change.pos);
            },
            .remove => {
                try target.insert(target.context, change.pos, change.text);
                cursor.inserted(change.pos, change.text.len);
            },
            .cursor => cursor.moved(change.pos),
        }
    }
    self.state -= 1;
    return cursor.position();
}

/// Redoes the next group; returns the cursor position, or null if there was
/// nothing to redo.
pub fn redo(self: *UndoStack, comptime Context: type, target: Target(Context)) Allocator.Error!?usize {
    if (!self.canRedo()) return null;
    const group = &self.groups.items[self.state];
    var cursor: CursorResult = .{};
    for (group.changes.items) |change| {
        switch (change.kind) {
            .insert => {
                try target.insert(target.context, change.pos, change.text);
                cursor.inserted(change.pos, change.text.len);
            },
            .remove => {
                try target.remove(target.context, change.pos, change.pos + change.text.len);
                cursor.removed(change.pos);
            },
            .cursor => cursor.moved(change.pos),
        }
    }
    self.state += 1;
    return cursor.position();
}

/// editPos / editLength from QTextDocumentPrivate::undoRedo.
const CursorResult = struct {
    pos: ?usize = null,
    len: usize = 0,

    fn removed(c: *CursorResult, at: usize) void {
        c.pos = at;
        c.len = 0;
    }

    fn inserted(c: *CursorResult, at: usize, n: usize) void {
        if (c.pos != at) c.len = 0;
        c.pos = at;
        c.len += n;
    }

    fn moved(c: *CursorResult, at: usize) void {
        c.pos = at;
        c.len = 0;
    }

    fn position(c: CursorResult) ?usize {
        return if (c.pos) |pos| pos + c.len else null;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const TestText = struct {
    text: std.ArrayList(u8) = .empty,

    fn insert(self: *TestText, at: usize, bytes: []const u8) Allocator.Error!void {
        try self.text.insertSlice(testing.allocator, at, bytes);
    }

    fn remove(self: *TestText, start: usize, end_: usize) Allocator.Error!void {
        self.text.replaceRangeAssumeCapacity(start, end_ - start, &.{});
    }

    fn target(self: *TestText) Target(*TestText) {
        return .{ .context = self, .insert = insert, .remove = remove };
    }
};

/// Applies and records one change the way Editor does.
fn apply(stack: *UndoStack, doc: *TestText, kind: Change.Kind, pos: usize, bytes: []const u8) !void {
    try stack.reserve();
    const owned = try testing.allocator.dupe(u8, bytes);
    switch (kind) {
        .insert => try doc.insert(pos, bytes),
        .remove => try doc.remove(pos, pos + bytes.len),
        .cursor => unreachable,
    }
    stack.record(kind, pos, owned);
}

fn type1(stack: *UndoStack, doc: *TestText, pos: usize, bytes: []const u8) !void {
    stack.begin(.plain, pos);
    try apply(stack, doc, .insert, pos, bytes);
    try stack.end();
}

test "typing merges into one step; undo puts the cursor where it began" {
    var stack: UndoStack = .init(testing.allocator);
    defer stack.deinit();
    var doc: TestText = .{};
    defer doc.text.deinit(testing.allocator);

    for ("abc", 0..) |c, i| try type1(&stack, &doc, i, &.{c});
    try testing.expectEqual(1, stack.groups.items.len);
    try testing.expect(stack.isModified());

    try testing.expectEqual(@as(?usize, 0), try stack.undo(*TestText, doc.target()));
    try testing.expectEqualStrings("", doc.text.items);
    try testing.expect(!stack.isModified());
    try testing.expectEqual(@as(?usize, 3), try stack.redo(*TestText, doc.target()));
    try testing.expectEqualStrings("abc", doc.text.items);
}

test "saving and non-contiguous typing start new steps" {
    var stack: UndoStack = .init(testing.allocator);
    defer stack.deinit();
    var doc: TestText = .{};
    defer doc.text.deinit(testing.allocator);

    try type1(&stack, &doc, 0, "a");
    stack.markSaved();
    try type1(&stack, &doc, 1, "b");
    try testing.expectEqual(2, stack.groups.items.len);
    try type1(&stack, &doc, 0, "c");
    try testing.expectEqual(3, stack.groups.items.len);
    try testing.expectEqualStrings("cab", doc.text.items);

    _ = try stack.undo(*TestText, doc.target());
    _ = try stack.undo(*TestText, doc.target());
    try testing.expect(!stack.isModified());
    // A new change after undo drops the redo history.
    try type1(&stack, &doc, 1, "x");
    try testing.expect(!stack.canRedo());
    try testing.expectEqualStrings("ax", doc.text.items);
}

test "backspace and delete merge; undo restores with the cursor after the text" {
    var stack: UndoStack = .init(testing.allocator);
    defer stack.deinit();
    var doc: TestText = .{};
    defer doc.text.deinit(testing.allocator);
    try doc.insert(0, "hello");
    stack.markSaved();
    try type1(&stack, &doc, 5, "!"); // make the document modified

    for (0..3) |i| {
        stack.begin(.plain, 6 - i);
        try apply(&stack, &doc, .remove, 5 - i, doc.text.items[5 - i .. 6 - i]);
        try stack.end();
    }
    try testing.expectEqualStrings("hel", doc.text.items);
    try testing.expectEqual(2, stack.groups.items.len);
    try testing.expectEqual(@as(?usize, 6), try stack.undo(*TestText, doc.target()));
    try testing.expectEqualStrings("hello!", doc.text.items);

    stack.begin(.plain, 0);
    try apply(&stack, &doc, .remove, 0, "h");
    try stack.end();
    stack.begin(.plain, 0);
    try apply(&stack, &doc, .remove, 0, "e");
    try stack.end();
    // The redo history went away; the two Delete presses merged.
    try testing.expectEqual(2, stack.groups.items.len);
    try testing.expectEqual(@as(?usize, 2), try stack.undo(*TestText, doc.target()));
    try testing.expectEqualStrings("hello!", doc.text.items);
}

test "a cursor block is one step and restores the cursor" {
    var stack: UndoStack = .init(testing.allocator);
    defer stack.deinit();
    var doc: TestText = .{};
    defer doc.text.deinit(testing.allocator);
    try doc.insert(0, "one\ntwo");

    // Like moving a line: cursor at 5, changes start at 0.
    stack.begin(.cursor_block, 5);
    try apply(&stack, &doc, .remove, 0, "one\ntwo");
    try apply(&stack, &doc, .insert, 0, "two\none");
    try stack.end();
    try testing.expectEqualStrings("two\none", doc.text.items);

    try testing.expectEqual(@as(?usize, 5), try stack.undo(*TestText, doc.target()));
    try testing.expectEqualStrings("one\ntwo", doc.text.items);
    try testing.expectEqual(@as(?usize, 7), try stack.redo(*TestText, doc.target()));
    try testing.expectEqualStrings("two\none", doc.text.items);
}

test "newlines never merge" {
    var stack: UndoStack = .init(testing.allocator);
    defer stack.deinit();
    var doc: TestText = .{};
    defer doc.text.deinit(testing.allocator);
    try type1(&stack, &doc, 0, "a");
    try type1(&stack, &doc, 1, "\n");
    try type1(&stack, &doc, 2, "b");
    try testing.expectEqual(3, stack.groups.items.len);
}
