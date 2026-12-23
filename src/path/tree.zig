//! Values kept by path, arranged by directory: what is at a path costs one
//! lookup, and what is below one costs what is there, however much is kept
//! elsewhere.
//!
//! A map alone answers the first and has to be read whole for the second,
//! and a sorted list moves its tail for every path put in. So each directory
//! above a value has a node here as well, linked to the nodes in it, and
//! putting a value in makes those that are missing: one, or none, in a tree
//! that is put in from the top, and as many as the path is deep at most. A
//! directory needs no value of its own to be passed through, so a subtree is
//! found whole when the value at its top is gone, or was never there.
const std = @import("std");
const aegis = @import("aegis");
const Allocator = std.mem.Allocator;
const assert = aegis.assert.invariant;
const path_cmp = @import("../path.zig");
const shakedown = @import("shakedown");

pub fn PathTree(comptime V: type) type {
    return struct {
        const Self = @This();

        /// Every node by its path. The key is the node's own path.
        nodes: path_cmp.Set(*Node),
        /// How many of them hold a value.
        held: usize,

        pub const empty: Self = .{ .nodes = .empty, .held = 0 };

        /// One path. It stays where it is until it is removed.
        pub const Node = struct {
            /// Owned by the tree, and freed with the node.
            path: []u8,
            /// Null for a directory that is only above one that has a value.
            /// What the value owns is the caller's to release.
            value: ?V = null,
            parent: ?*Node = null,
            children: std.DoublyLinkedList = .{},
            /// This node among its parent's children.
            sibling: std.DoublyLinkedList.Node = .{},

            fn of(link: *std.DoublyLinkedList.Node) *Node {
                return @fieldParentPtr("sibling", link);
            }
        };

        /// Frees every node and its path. The values are the caller's.
        pub fn deinit(t: *Self, gpa: Allocator) void {
            for (t.nodes.values()) |node| {
                gpa.free(node.path);
                gpa.destroy(node);
            }
            t.nodes.deinit(gpa);
            t.* = undefined;
        }

        /// How many paths have a value.
        pub fn count(t: *const Self) usize {
            return t.held;
        }

        /// The node at `subject`, when it has a value.
        pub fn get(t: *const Self, subject: []const u8) ?*Node {
            const node = t.nodes.get(subject) orelse return null;
            return if (node.value == null) null else node;
        }

        pub fn getPtr(t: *const Self, subject: []const u8) ?*V {
            const node = t.get(subject) orelse return null;
            return &node.value.?;
        }

        /// Puts `value` at `subject`, which has none. The path is copied. On
        /// failure nothing is put in, and the value is still the caller's.
        pub fn put(t: *Self, gpa: Allocator, subject: []const u8, value: V) Allocator.Error!*Node {
            const node = t.nodes.get(subject) orelse try t.make(gpa, subject);
            assert(node.value == null, "node.value == null");
            node.value = value;
            t.held += 1;
            return node;
        }

        /// Takes the value of `node` out, with every directory that was only
        /// above it. What the value owned is released already. The node and
        /// its path are gone where nothing is below them.
        pub fn remove(t: *Self, gpa: Allocator, node: *Node) void {
            assert(node.value != null, "node.value != null");
            node.value = null;
            t.held -= 1;
            t.prune(gpa, node);
        }

        /// Every node with a value, in no order. None may be put in or
        /// removed meanwhile.
        pub fn all(t: *const Self) All {
            return .{ .nodes = t.nodes.values() };
        }

        pub const All = struct {
            nodes: []const *Node,

            pub fn next(a: *All) ?*Node {
                while (a.nodes.len != 0) {
                    const node = a.nodes[0];
                    a.nodes = a.nodes[1..];
                    path_cmp.look();
                    if (node.value != null) return node;
                }
                return null;
            }
        };

        /// The nodes with a value at `subject` and below it, a directory
        /// before what is in it. `subject` is read here and not again.
        pub fn below(t: *const Self, subject: []const u8) Below {
            const top = t.nodes.get(subject);
            return .{ .top = top, .upcoming = top };
        }

        /// A walk of one subtree. The node `next` answered may be removed
        /// before `next` is asked again; anything else in the subtree may
        /// not, but what is below that node after `over`.
        pub const Below = struct {
            top: ?*Node,
            /// The node to look at next, found before the one before it is
            /// handed out. It is never above that one, so removing that one
            /// leaves it, and what is above it, where they are.
            upcoming: ?*Node,
            last: ?*Node = null,

            pub fn next(b: *Below) ?*Node {
                while (b.upcoming) |node| {
                    path_cmp.look();
                    b.upcoming = if (node.children.first) |first| Node.of(first) else b.past(node);
                    if (node.value == null) continue;
                    b.last = node;
                    return node;
                }
                return null;
            }

            /// Leaves out what is below the node `next` answered last, which
            /// has not been removed.
            pub fn over(b: *Below) void {
                b.upcoming = b.past(b.last.?);
            }

            /// The first node after everything below `node`.
            fn past(b: *const Below, node: *Node) ?*Node {
                var at = node;
                while (b.top != at) : (at = at.parent.?) {
                    if (at.sibling.next) |link| return Node.of(link);
                }
                return null;
            }
        };

        /// Makes the node at `subject` and those missing above it. The first
        /// has no value yet, which only `put` lets stand.
        fn make(t: *Self, gpa: Allocator, subject: []const u8) Allocator.Error!*Node {
            const made = try t.create(gpa, subject);
            errdefer t.prune(gpa, made);
            var child = made;
            while (path_cmp.above(child.path)) |dir| {
                const present = t.nodes.get(dir);
                const parent = present orelse try t.create(gpa, dir);
                parent.children.append(&child.sibling);
                child.parent = parent;
                if (present != null) break;
                child = parent;
            }
            return made;
        }

        fn create(t: *Self, gpa: Allocator, subject: []const u8) Allocator.Error!*Node {
            try t.nodes.ensureUnusedCapacity(gpa, 1);
            const node = try gpa.create(Node);
            errdefer gpa.destroy(node);
            node.* = .{ .path = try gpa.dupe(u8, subject) };
            t.nodes.putAssumeCapacityNoClobber(node.path, node);
            return node;
        }

        /// Frees `bottom` and each directory above it for as long as there is
        /// neither a value at it nor a node in it.
        fn prune(t: *Self, gpa: Allocator, bottom: *Node) void {
            var node = bottom;
            while (node.value == null and node.children.first == null) {
                const parent = node.parent;
                if (parent) |dir| dir.children.remove(&node.sibling);
                const known = t.nodes.swapRemove(node.path);
                assert(known, "known");
                gpa.free(node.path);
                gpa.destroy(node);
                node = parent orelse return;
            }
        }

        /// For a test: whether every node is known by its own path, is among
        /// the children of the directory it is in and of no other, and has a
        /// value or something below it.
        pub fn sound(t: *const Self) bool {
            var held: usize = 0;
            var inside: usize = 0;
            var linked: usize = 0;
            for (t.nodes.keys(), t.nodes.values()) |key, node| {
                if (key.ptr != node.path.ptr or key.len != node.path.len) return false;
                if (node.value != null) held += 1;
                if (node.value == null and node.children.first == null) return false;
                if (path_cmp.above(node.path)) |dir| {
                    const parent = node.parent orelse return false;
                    if (t.nodes.get(dir) != parent) return false;
                    inside += 1;
                } else if (node.parent != null) return false;
                var link = node.children.first;
                while (link) |at| : (link = at.next) {
                    if (Node.of(at).parent != node) return false;
                    linked += 1;
                }
            }
            return held == t.held and linked == inside;
        }
    };
}

const testing = std.testing;
const expect = shakedown.expect;
const gen = shakedown.gen;

test "what is below a path costs what is there" {
    const gpa = testing.allocator;
    var costs: [2]usize = undefined;
    for (&costs, [_]usize{ 10, 1000 }) |*cost, beside| {
        var t: PathTree(usize) = .empty;
        defer t.deinit(gpa);
        var buf: [64]u8 = undefined;
        for (0..beside) |i| _ = try t.put(gpa, try std.mem.print(&buf, "/w/beside/{d}", .{i}), i);
        for (0..8) |i| _ = try t.put(gpa, try std.mem.print(&buf, "/w/wanted/{d}", .{i}), i);

        const before = path_cmp.test_access.looks;
        var found: usize = 0;
        var below = t.below("/w/wanted");
        while (below.next()) |node| {
            found += 1;
            t.remove(gpa, node);
        }
        cost.* = path_cmp.test_access.looks - before;
        try expect.equal(@as(usize, 8), found);
        try expect.equal(beside, t.count());
        try testing.expect(t.sound());
    }
    try expect.equal(costs[0], costs[1]);
}

test "a subtree is found whole without a value at its top" {
    const gpa = testing.allocator;
    var t: PathTree(void) = .empty;
    defer t.deinit(gpa);
    for ([_][]const u8{ "/w/a/b/c", "/w/a/d", "/w/ab", "/w" }) |subject| _ = try t.put(gpa, subject, {});
    try testing.expect(t.get("/w/a") == null);

    var below = t.below("/w/a");
    var found: usize = 0;
    while (below.next()) |node| {
        try testing.expect(path_cmp.within("/w/a", node.path));
        t.remove(gpa, node);
        found += 1;
    }
    try expect.equal(@as(usize, 2), found);
    // Nothing is left of the directories that were only above those two.
    try testing.expect(t.nodes.get("/w/a") == null);
    try expect.equal(@as(usize, 2), t.count());
    try testing.expect(t.sound());
}

test "a value that cannot be put in leaves no directory behind" {
    const gpa = testing.allocator;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(gpa, .{});
        const failing_gpa = failing.allocator();
        var t: PathTree(void) = .empty;
        defer t.deinit(failing_gpa);
        _ = try t.put(failing_gpa, "/w/here", {});
        const nodes = t.nodes.count();
        failing.fail_index = failing.alloc_index + fail_index;
        const answer = t.put(failing_gpa, "/w/a/b/c", {});
        failing.fail_index = std.math.maxInt(usize);
        if (answer) |_| {
            try expect.equal(@as(usize, 2), t.count());
            try testing.expect(t.sound());
            break;
        } else |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(nodes, t.nodes.count());
            try expect.equal(@as(usize, 1), t.count());
            try testing.expect(t.sound());
            _ = try t.put(failing_gpa, "/w/a/b/c", {});
            try testing.expect(t.sound());
        }
    }
    // Three paths and the nodes they are at.
    try testing.expect(fail_index >= 6);
}

test "a tree of paths holds what a plain list of them would" {
    try shakedown.check(testing.allocator, {}, againstList, .{});
}

fn againstList(_: void, c: *shakedown.Case) !void {
    const s = c.source;
    const names = [_][]const u8{ "/", "/a", "/a/a", "/a/a/a", "/a/a/b", "/a/b", "/ab", "/b", "/b/a/a", "/b/a/b" };
    var t: PathTree(usize) = .empty;
    defer t.deinit(testing.allocator);
    var listed: [names.len]bool = @splat(false);

    var steps: usize = 0;
    while (steps < 40 and s.more(12)) : (steps += 1) {
        const at = gen.intRange(s, usize, 0, names.len - 1);
        const subject = names[at];
        switch (gen.intRange(s, u8, 0, 3)) {
            0, 1 => if (!listed[at]) {
                _ = try t.put(testing.allocator, subject, at);
                listed[at] = true;
            },
            2 => if (t.get(subject)) |node| {
                t.remove(testing.allocator, node);
                listed[at] = false;
            },
            // Some of a subtree, chosen as it is walked.
            else => {
                var visited: [names.len]bool = @splat(false);
                var left_out: [names.len]bool = @splat(false);
                var below = t.below(subject);
                while (below.next()) |node| {
                    const found = node.value.?;
                    try testing.expect(listed[found] and !visited[found] and !left_out[found]);
                    visited[found] = true;
                    if (s.chance(200_000)) {
                        below.over();
                        for (names, 0..) |name, i| {
                            if (i != found and path_cmp.within(names[found], name)) left_out[i] = true;
                        }
                    }
                    if (gen.boolean(s)) {
                        t.remove(testing.allocator, node);
                        listed[found] = false;
                    }
                }
                for (names, 0..) |name, i| {
                    if (listed[i] and !left_out[i]) try expect.equal(path_cmp.within(subject, name), visited[i]);
                }
            },
        }
        try testing.expect(t.sound());
        var held: usize = 0;
        for (names, listed, 0..) |name, is_listed, i| {
            if (is_listed) held += 1;
            try expect.equal(@as(?usize, if (is_listed) i else null), if (t.getPtr(name)) |value| value.* else null);
        }
        try expect.equal(held, t.count());
    }
}
