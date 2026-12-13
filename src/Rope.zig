//! Text storage: a binary tree whose leaves hold up to `max_leaf_len` bytes.
//!
//! Every node caches the byte length, newline count, height and leaf count of
//! its subtree, so offsets and line starts are found in O(log n). Inserts and
//! deletes modify leaves in place where possible and touch only the path to
//! the affected leaves. A subtree that grows taller than
//! 2 * ceil(log2(leaves)) + 2 is rebuilt perfectly balanced (scapegoat-style),
//! which keeps the amortized cost per edit logarithmic.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const Rope = @This();

/// Small leaves in tests, so that short inputs exercise splitting and
/// rebalancing.
pub const max_leaf_len: usize = if (builtin.is_test) 8 else 1024;

allocator: Allocator,
/// Never null: an empty document is a single empty leaf.
root: *Node,

const Node = struct {
    len: usize,
    newlines: usize,
    height: usize,
    leaf_count: usize,
    kind: union(enum) {
        /// Only the first `len` bytes are text.
        leaf: *[max_leaf_len]u8,
        branch: struct {
            left: *Node,
            right: *Node,
        },
    },

    fn text(node: *const Node) []u8 {
        return node.kind.leaf[0..node.len];
    }
};

pub fn init(allocator: Allocator) Allocator.Error!Rope {
    return .{ .allocator = allocator, .root = try createLeaf(allocator, "") };
}

pub fn fromText(allocator: Allocator, text: []const u8) Allocator.Error!Rope {
    return .{ .allocator = allocator, .root = try buildTree(allocator, text) };
}

/// Reads all of `reader` straight into leaves, without an intermediate copy
/// of the whole input.
pub fn fromReader(allocator: Allocator, reader: *std.Io.Reader) !Rope {
    var leaves: std.ArrayList(*Node) = .empty;
    defer leaves.deinit(allocator);
    errdefer for (leaves.items) |leaf| destroyNode(allocator, leaf);

    while (true) {
        var chunk: [max_leaf_len]u8 = undefined;
        const n = try reader.readSliceShort(&chunk);
        if (n == 0 and leaves.items.len > 0) break;

        const leaf = try createLeaf(allocator, chunk[0..n]);
        leaves.append(allocator, leaf) catch |err| {
            destroyNode(allocator, leaf);
            return err;
        };
        if (n < chunk.len) break;
    }

    return .{ .allocator = allocator, .root = try linkWithNewBranches(allocator, leaves.items) };
}

pub fn deinit(self: *Rope) void {
    destroyTree(self.allocator, self.root);
    self.* = undefined;
}

pub fn len(self: Rope) usize {
    return self.root.len;
}

/// Number of lines: newlines + 1 (a trailing newline starts an empty line).
pub fn lineCount(self: Rope) usize {
    return self.root.newlines + 1;
}

/// Byte offset of the first byte of line `row`.
pub fn lineStart(self: Rope, row: usize) usize {
    assert(row < self.lineCount());
    if (row == 0) return 0;
    return offsetAfterNewline(self.root, row);
}

/// Byte offset of the '\n' ending line `row`, or the document length for the
/// last line.
pub fn lineEnd(self: Rope, row: usize) usize {
    if (row + 1 < self.lineCount()) return self.lineStart(row + 1) - 1;
    return self.len();
}

/// The line containing byte `offset` (the number of newlines before it).
/// `offset` may equal `len()`.
pub fn lineOf(self: Rope, offset: usize) usize {
    assert(offset <= self.len());
    var node = self.root;
    var i = offset;
    var row: usize = 0;
    while (true) {
        switch (node.kind) {
            .leaf => return row + std.mem.countScalar(u8, node.text()[0..i], '\n'),
            .branch => |branch| {
                if (i < branch.left.len) {
                    node = branch.left;
                } else {
                    i -= branch.left.len;
                    row += branch.left.newlines;
                    node = branch.right;
                }
            },
        }
    }
}

pub fn byteAt(self: Rope, offset: usize) u8 {
    assert(offset < self.len());
    var node = self.root;
    var i = offset;
    while (true) {
        switch (node.kind) {
            .leaf => return node.text()[i],
            .branch => |branch| {
                if (i < branch.left.len) {
                    node = branch.left;
                } else {
                    i -= branch.left.len;
                    node = branch.right;
                }
            },
        }
    }
}

/// Appends a copy of bytes `start..end` to `out`.
pub fn appendRange(self: Rope, allocator: Allocator, start: usize, end: usize, out: *std.ArrayList(u8)) Allocator.Error!void {
    assert(start <= end and end <= self.len());
    try out.ensureUnusedCapacity(allocator, end - start);
    appendRangeOf(self.root, start, end, out);
}

pub fn writeTo(self: Rope, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writeNode(self.root, writer);
}

pub fn insert(self: *Rope, offset: usize, text: []const u8) Allocator.Error!void {
    assert(offset <= self.len());
    if (text.len == 0) return;
    self.root = try self.insertInto(self.root, offset, text);
}

pub fn delete(self: *Rope, start: usize, end: usize) Allocator.Error!void {
    assert(start <= end and end <= self.len());
    if (start == end) return;

    if (start == 0 and end == self.len()) {
        // Allocate the replacement first so a failure leaves the text intact.
        const empty = try createLeaf(self.allocator, "");
        destroyTree(self.allocator, self.root);
        self.root = empty;
        return;
    }
    self.root = self.deleteFrom(self.root, start, end).?;
}

/// Returns the node that replaces `node` in its parent.
fn insertInto(self: *Rope, node: *Node, offset: usize, text: []const u8) Allocator.Error!*Node {
    switch (node.kind) {
        .leaf => |buffer| {
            if (node.len + text.len <= max_leaf_len) {
                std.mem.copyBackwards(u8, buffer[offset + text.len .. node.len + text.len], buffer[offset..node.len]);
                @memcpy(buffer[offset..][0..text.len], text);
                node.len += text.len;
                node.newlines += countNewlines(text);
                return node;
            }

            // The leaf overflows: replace it by a balanced subtree.
            const combined = try std.mem.concat(self.allocator, u8, &.{ buffer[0..offset], text, buffer[offset..node.len] });
            defer self.allocator.free(combined);
            const subtree = try buildTree(self.allocator, combined);
            destroyNode(self.allocator, node);
            return subtree;
        },
        .branch => |branch| {
            if (offset <= branch.left.len) {
                setBranch(node, try self.insertInto(branch.left, offset, text), branch.right);
            } else {
                setBranch(node, branch.left, try self.insertInto(branch.right, offset - branch.left.len, text));
            }
            return self.rebalanceIfNeeded(node);
        },
    }
}

/// Returns the node that replaces `node`, or null if the whole subtree was
/// deleted.
fn deleteFrom(self: *Rope, node: *Node, start: usize, end: usize) ?*Node {
    if (start == 0 and end == node.len) {
        destroyTree(self.allocator, node);
        return null;
    }

    switch (node.kind) {
        .leaf => |buffer| {
            node.newlines -= countNewlines(buffer[start..end]);
            std.mem.copyForwards(u8, buffer[start..], buffer[end..node.len]);
            node.len -= end - start;
            return node;
        },
        .branch => |branch| {
            const left_len = branch.left.len;
            var left: ?*Node = branch.left;
            var right: ?*Node = branch.right;
            if (start < left_len) {
                left = self.deleteFrom(branch.left, start, @min(end, left_len));
            }
            if (end > left_len) {
                right = self.deleteFrom(branch.right, @max(start, left_len) - left_len, end - left_len);
            }

            const l = left orelse {
                self.allocator.destroy(node);
                return right;
            };
            const r = right orelse {
                self.allocator.destroy(node);
                return l;
            };
            setBranch(node, l, r);
            return self.rebalanceIfNeeded(node);
        },
    }
}

fn maxHeightFor(leaf_count: usize) usize {
    return 2 * std.math.log2_int_ceil(usize, leaf_count) + 2;
}

/// Never fails: if the rebuild cannot allocate, the subtree stays as it is,
/// which is still a valid (if less balanced) rope.
fn rebalanceIfNeeded(self: *Rope, node: *Node) *Node {
    if (node.height <= maxHeightFor(node.leaf_count)) return node;
    return self.rebuild(node) catch node;
}

/// Rebuilds a subtree perfectly balanced, merging neighbouring leaves that fit
/// into one. All allocation happens before the tree is modified.
fn rebuild(self: *Rope, node: *Node) Allocator.Error!*Node {
    const gpa = self.allocator;

    var leaves: std.ArrayList(*Node) = .empty;
    defer leaves.deinit(gpa);
    var branches: std.ArrayList(*Node) = .empty;
    defer branches.deinit(gpa);
    try leaves.ensureTotalCapacity(gpa, node.leaf_count);
    try branches.ensureTotalCapacity(gpa, node.leaf_count - 1);

    collectNodes(node, &leaves, &branches);

    var kept: usize = 0;
    for (leaves.items) |leaf| {
        if (kept > 0) {
            const previous = leaves.items[kept - 1];
            if (previous.len + leaf.len <= max_leaf_len) {
                appendToLeaf(previous, leaf.text());
                destroyNode(gpa, leaf);
                continue;
            }
        }
        leaves.items[kept] = leaf;
        kept += 1;
    }
    leaves.shrinkRetainingCapacity(kept);

    while (branches.items.len > kept - 1) gpa.destroy(branches.pop().?);

    return linkBalanced(leaves.items, branches.items);
}

fn collectNodes(node: *Node, leaves: *std.ArrayList(*Node), branches: *std.ArrayList(*Node)) void {
    switch (node.kind) {
        .leaf => leaves.appendAssumeCapacity(node),
        .branch => |branch| {
            branches.appendAssumeCapacity(node);
            collectNodes(branch.left, leaves, branches);
            collectNodes(branch.right, leaves, branches);
        },
    }
}

/// Links `leaves` into a balanced tree using pre-allocated `branches`
/// (exactly leaves.len - 1 of them).
fn linkBalanced(leaves: []const *Node, branches: []const *Node) *Node {
    assert(leaves.len >= 1);
    assert(branches.len == leaves.len - 1);
    if (leaves.len == 1) return leaves[0];

    const mid = leaves.len / 2;
    const node = branches[0];
    const left = linkBalanced(leaves[0..mid], branches[1..mid]);
    const right = linkBalanced(leaves[mid..], branches[mid..]);
    setBranch(node, left, right);
    return node;
}

fn createLeaf(allocator: Allocator, bytes: []const u8) Allocator.Error!*Node {
    assert(bytes.len <= max_leaf_len);
    const buffer = try allocator.create([max_leaf_len]u8);
    errdefer allocator.destroy(buffer);
    const node = try allocator.create(Node);

    @memcpy(buffer[0..bytes.len], bytes);
    node.* = .{
        .len = bytes.len,
        .newlines = countNewlines(bytes),
        .height = 0,
        .leaf_count = 1,
        .kind = .{ .leaf = buffer },
    };
    return node;
}

fn setBranch(node: *Node, left: *Node, right: *Node) void {
    node.* = .{
        .len = left.len + right.len,
        .newlines = left.newlines + right.newlines,
        .height = 1 + @max(left.height, right.height),
        .leaf_count = left.leaf_count + right.leaf_count,
        .kind = .{ .branch = .{ .left = left, .right = right } },
    };
}

/// Builds a balanced tree from `text`, spreading the bytes evenly over the
/// leaves so that each has room for further inserts.
fn buildTree(allocator: Allocator, text: []const u8) Allocator.Error!*Node {
    const leaf_count = @max(1, std.math.divCeil(usize, text.len, max_leaf_len) catch unreachable);

    const leaves = try allocator.alloc(*Node, leaf_count);
    defer allocator.free(leaves);

    var made: usize = 0;
    errdefer for (leaves[0..made]) |leaf| destroyNode(allocator, leaf);
    var start: usize = 0;
    while (made < leaf_count) : (made += 1) {
        const piece_len = std.math.divCeil(usize, text.len - start, leaf_count - made) catch unreachable;
        leaves[made] = try createLeaf(allocator, text[start..][0..piece_len]);
        start += piece_len;
    }

    return linkWithNewBranches(allocator, leaves);
}

/// On failure the leaves are untouched and still owned by the caller.
fn linkWithNewBranches(allocator: Allocator, leaves: []const *Node) Allocator.Error!*Node {
    const branches = try allocator.alloc(*Node, leaves.len - 1);
    defer allocator.free(branches);

    var made: usize = 0;
    errdefer for (branches[0..made]) |branch| allocator.destroy(branch);
    while (made < branches.len) : (made += 1) {
        branches[made] = try allocator.create(Node);
    }

    return linkBalanced(leaves, branches);
}

fn appendToLeaf(leaf: *Node, bytes: []const u8) void {
    assert(leaf.len + bytes.len <= max_leaf_len);
    @memcpy(leaf.kind.leaf[leaf.len..][0..bytes.len], bytes);
    leaf.len += bytes.len;
    leaf.newlines += countNewlines(bytes);
}

fn destroyNode(allocator: Allocator, node: *Node) void {
    switch (node.kind) {
        .leaf => |buffer| allocator.destroy(buffer),
        .branch => {},
    }
    allocator.destroy(node);
}

fn destroyTree(allocator: Allocator, node: *Node) void {
    switch (node.kind) {
        .leaf => {},
        .branch => |branch| {
            destroyTree(allocator, branch.left);
            destroyTree(allocator, branch.right);
        },
    }
    destroyNode(allocator, node);
}

fn countNewlines(bytes: []const u8) usize {
    return std.mem.countScalar(u8, bytes, '\n');
}

/// Offset just past the `n`th newline of the subtree (n >= 1).
fn offsetAfterNewline(node: *const Node, n: usize) usize {
    assert(n >= 1 and n <= node.newlines);
    switch (node.kind) {
        .leaf => {
            var seen: usize = 0;
            for (node.text(), 0..) |byte, i| {
                if (byte == '\n') {
                    seen += 1;
                    if (seen == n) return i + 1;
                }
            }
            unreachable;
        },
        .branch => |branch| {
            if (n <= branch.left.newlines) return offsetAfterNewline(branch.left, n);
            return branch.left.len + offsetAfterNewline(branch.right, n - branch.left.newlines);
        },
    }
}

fn appendRangeOf(node: *const Node, start: usize, end: usize, out: *std.ArrayList(u8)) void {
    if (start >= end) return;
    switch (node.kind) {
        .leaf => out.appendSliceAssumeCapacity(node.text()[start..end]),
        .branch => |branch| {
            const left_len = branch.left.len;
            if (start < left_len) appendRangeOf(branch.left, start, @min(end, left_len), out);
            if (end > left_len) appendRangeOf(branch.right, @max(start, left_len) - left_len, end - left_len, out);
        },
    }
}

fn writeNode(node: *const Node, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (node.kind) {
        .leaf => try writer.writeAll(node.text()),
        .branch => |branch| {
            try writeNode(branch.left, writer);
            try writeNode(branch.right, writer);
        },
    }
}

const testing = std.testing;

fn toOwnedText(self: Rope, allocator: Allocator) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    try self.appendRange(allocator, 0, self.len(), &list);
    return list.toOwnedSlice(allocator);
}

/// Verifies cached summaries and the height bound; returns the subtree length.
fn checkNode(node: *const Node) usize {
    switch (node.kind) {
        .leaf => {
            assert(node.len <= max_leaf_len);
            assert(node.height == 0 and node.leaf_count == 1);
            assert(node.newlines == countNewlines(node.text()));
            return node.len;
        },
        .branch => |branch| {
            const left_len = checkNode(branch.left);
            const right_len = checkNode(branch.right);
            assert(node.len == left_len + right_len);
            assert(node.newlines == branch.left.newlines + branch.right.newlines);
            assert(node.height == 1 + @max(branch.left.height, branch.right.height));
            assert(node.leaf_count == branch.left.leaf_count + branch.right.leaf_count);
            assert(node.height <= maxHeightFor(node.leaf_count));
            return node.len;
        },
    }
}

fn expectText(rope: Rope, expected: []const u8) !void {
    _ = checkNode(rope.root);
    const actual = try rope.toOwnedText(testing.allocator);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "empty rope" {
    var rope = try Rope.init(testing.allocator);
    defer rope.deinit();
    try testing.expectEqual(@as(usize, 0), rope.len());
    try testing.expectEqual(@as(usize, 1), rope.lineCount());
    try expectText(rope, "");
}

test "fromText round-trips" {
    const inputs = [_][]const u8{ "", "a", "1234567", "12345678", "123456789", "Hello, dear world!\nSecond line\n\nfourth" };
    for (inputs) |input| {
        var rope = try Rope.fromText(testing.allocator, input);
        defer rope.deinit();
        try expectText(rope, input);
    }
}

test "fromReader round-trips" {
    const input = "line one\nline two\nline three is a bit longer\n";
    var reader: std.Io.Reader = .fixed(input);
    var rope = try Rope.fromReader(testing.allocator, &reader);
    defer rope.deinit();
    try expectText(rope, input);
}

test "insert" {
    var rope = try Rope.fromText(testing.allocator, "world");
    defer rope.deinit();
    try rope.insert(0, "Hello ");
    try rope.insert(rope.len(), "!");
    try rope.insert(5, ",");
    try expectText(rope, "Hello, world!");
}

test "delete" {
    var rope = try Rope.fromText(testing.allocator, "Hello, cruel world!");
    defer rope.deinit();
    try rope.delete(5, 12);
    try expectText(rope, "Hello world!");
    try rope.delete(0, rope.len());
    try expectText(rope, "");
    try rope.insert(0, "again");
    try expectText(rope, "again");
}

test "line starts, line ends and byteAt" {
    var rope = try Rope.fromText(testing.allocator, "first\nsecond line\n\nlast");
    defer rope.deinit();
    try testing.expectEqual(@as(usize, 4), rope.lineCount());
    try testing.expectEqual(@as(usize, 0), rope.lineStart(0));
    try testing.expectEqual(@as(usize, 5), rope.lineEnd(0));
    try testing.expectEqual(@as(usize, 6), rope.lineStart(1));
    try testing.expectEqual(@as(usize, 17), rope.lineEnd(1));
    try testing.expectEqual(@as(usize, 18), rope.lineStart(2));
    try testing.expectEqual(@as(usize, 18), rope.lineEnd(2));
    try testing.expectEqual(@as(usize, 19), rope.lineStart(3));
    try testing.expectEqual(rope.len(), rope.lineEnd(3));
    for ("first\nsecond line\n\nlast", 0..) |byte, i| {
        try testing.expectEqual(byte, rope.byteAt(i));
    }
}

test "repeated inserts at one spot stay balanced" {
    var rope = try Rope.fromText(testing.allocator, "start|end");
    defer rope.deinit();
    for (0..1000) |i| try rope.insert(6 + i, "x");
    _ = checkNode(rope.root);
    try testing.expectEqual(@as(usize, 1009), rope.len());
}

test "random edits match a plain array" {
    var model: std.ArrayList(u8) = .empty;
    defer model.deinit(testing.allocator);
    var rope = try Rope.init(testing.allocator);
    defer rope.deinit();

    var prng: std.Random.DefaultPrng = .init(42);
    const random = prng.random();
    const alphabet = "abc\n";

    for (0..3000) |_| {
        if (model.items.len == 0 or random.boolean()) {
            var text: [12]u8 = undefined;
            const n = random.intRangeAtMost(usize, 1, text.len);
            for (text[0..n]) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
            const at = random.uintAtMost(usize, model.items.len);
            try model.insertSlice(testing.allocator, at, text[0..n]);
            try rope.insert(at, text[0..n]);
        } else {
            const start = random.uintLessThan(usize, model.items.len);
            const end = random.intRangeAtMost(usize, start, @min(model.items.len, start + 20));
            model.replaceRangeAssumeCapacity(start, end - start, &.{});
            try rope.delete(start, end);
        }
        try expectText(rope, model.items);
        try testing.expectEqual(std.mem.countScalar(u8, model.items, '\n') + 1, rope.lineCount());
        const probe = random.uintAtMost(usize, model.items.len);
        try testing.expectEqual(std.mem.countScalar(u8, model.items[0..probe], '\n'), rope.lineOf(probe));
    }
}
