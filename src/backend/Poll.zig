//! The portable backend: re-stat and re-list the watched paths on a timer.
//!
//! It needs nothing from the kernel, so it is the backend on every target
//! lookout has no notification mechanism for, and it is selectable
//! everywhere else, which is what lets one test suite hold every backend
//! to the same contract.
//!
//! The costs are the obvious ones: a change is seen up to
//! `@import("../options.zig").Options.poll_interval` after it happens, every watched
//! directory is listed and stat-ed on every tick, and a file created and
//! deleted between two ticks is never seen at all.

const std = @import("std");
const expect = @import("shakedown").expect;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const lookout = @import("../types.zig");
const Batch = @import("../Batch.zig");
const Tree = @import("../Tree.zig");
const reactor = @import("reactor");
const timing = @import("../timing.zig");
const Options = @import("../options.zig").Options;
const AddOptions = @import("../options.zig").AddOptions;
const milliseconds = @import("../options.zig").milliseconds;
const contract = @import("../watch_contract.zig");
const refusal = @import("../refusal.zig");
const Target = lookout.Target;
const WatchId = lookout.WatchId;

const Poll = @This();

gpa: Allocator,
interval_ms: u32,
tree: Tree,

/// Creates a backend that watches nothing. It holds no kernel resource
/// and allocates nothing, so its error set is empty: `lookout.Watcher.init`
/// still treats it as every other backend's init, and a watcher building
/// one beside its native backend needs no error path for it.
pub fn init(gpa: Allocator, _: Io, options: Options) error{}!Poll {
    var tree: Tree = .init(gpa, options.max_dir_entries, false);
    tree.check_contents = true;
    tree.always_to = options.poll_contents;
    return .{
        .gpa = gpa,
        .interval_ms = @max(1, milliseconds(options.poll_interval)),
        .tree = tree,
    };
}

test "a zero polling interval still sleeps between quiet scans" {
    const io = std.testing.io;
    var p = try Poll.init(std.testing.allocator, io, .{ .poll_interval = .fromMilliseconds(0) });
    defer p.deinit(io);
    try expect.equal(@as(u32, 1), p.interval_ms);
}

const shakedown = @import("shakedown");

test "polling racy entries compare bytes even when size and timestamps match" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // Files whose stat holds both timestamps fixed across positional
    // writes, as a coarse filesystem tick does.
    const Stamped = struct {
        mtime_ns: i96,
        ctime_ns: i96,

        const L = shakedown.Layer(@This(), .{ .dirStatFile = stat });

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            const l = L.of(userdata);
            var result = try dir.statFile(l.base, path, options);
            if (result.kind == .file) {
                result.mtime.nanoseconds = l.state.mtime_ns;
                result.ctime.nanoseconds = l.state.ctime_ns;
            }
            return result;
        }
    };
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "nested", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const nested = try tmp.dir.realPathFileAlloc(io, "nested", gpa);
    defer gpa.free(nested);
    const file_path = try std.Io.Dir.path.join(gpa, &.{ root, "nested", "file" });
    defer gpa.free(file_path);

    // The clock is in the same two-second filesystem tick as the stamps,
    // then crosses its edge; or, as a filesystem's coarser clock trails the
    // one the scan reads, the stamps are in the tick before the clock's.
    for ([_]bool{ false, true }) |trailing| for ([_]bool{ false, true }) |ctime_only| {
        for (0..3) |scope| {
            const now: i96 = if (trailing) 4 * std.time.ns_per_s + 5 * std.time.ns_per_ms else 3 * std.time.ns_per_s + 500 * std.time.ns_per_ms;
            const stamp: i96 = if (trailing) 4 * std.time.ns_per_s - 10 * std.time.ns_per_ms else 2 * std.time.ns_per_s;
            var clock: shakedown.Clock = .init(io, .{ .real = .fromNanoseconds(now) });
            var stamped: Stamped.L = .init(clock.io(), .{
                .mtime_ns = if (ctime_only) 0 else stamp,
                .ctime_ns = if (ctime_only) stamp else 0,
            });
            const timed = stamped.io();
            try tmp.dir.writeFile(io, .{ .sub_path = "nested/file", .data = "one" });
            var p = try Poll.init(gpa, io, .{});
            defer p.deinit(timed);
            var batch: Batch = .init(.{});
            defer batch.deinit(gpa);
            const watch_path = if (scope == 2) file_path else if (scope == 1) root else nested;
            try p.add(timed, .fromRaw(0), watch_path, .{ .recursive = scope == 1 }, &batch);
            try p.scan(timed, &batch);
            try expect.equal(@as(usize, 0), batch.events.items.len);

            const file = try tmp.dir.openFile(io, "nested/file", .{ .mode = .read_write });
            defer file.close(io);
            for ([_][]const u8{ "two", "six", "ten" }, 0..) |bytes, index| {
                batch.reset(gpa);
                try file.writePositionalAll(io, bytes, 0);
                // A racy baseline must still compare content on the scan
                // where the timestamps first become strictly older.
                if (index == 2) clock.advance(.fromMilliseconds(500));
                try p.scan(timed, &batch);
                try expect.equal(@as(usize, 1), batch.events.items.len);
                try expect.equal(lookout.Kind.modified, batch.events.items[0].kind);
                try testing.expectEqualStrings(file_path, batch.events.items[0].path);
            }
            batch.reset(gpa);
            try p.scan(timed, &batch);
            try expect.equal(@as(usize, 0), batch.events.items.len);
        }
    };
}

test "a rewrite no stamp shows is seen where contents are always read, and is not otherwise" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // Both timestamps stay an hour old whatever is written: a file system that
    // does not keep them, or a writer that puts them back.
    const Still = struct {
        stamp: Io.Timestamp = .fromNanoseconds(0),

        const L = shakedown.Layer(@This(), .{ .dirStatFile = stat });

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            const layer = L.of(userdata);
            var result = try dir.statFile(layer.base, path, options);
            if (result.kind == .file) {
                result.mtime = layer.state.stamp;
                result.ctime = layer.state.stamp;
            }
            return result;
        }
    };
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const file_path = try std.Io.Dir.path.join(gpa, &.{ root, "file" });
    defer gpa.free(file_path);

    // The file by itself and in a directory; read, too large to be, and not.
    for ([_][]const u8{ root, file_path }) |watched| for ([_]u64{ 3, 2, 0 }) |size| {
        try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "one" });
        var clock: shakedown.Clock = .init(io, .{ .real = .fromNanoseconds(3600 * std.time.ns_per_s) });
        var still: Still.L = .init(clock.io(), .{});
        const timed = still.io();
        var p = try Poll.init(gpa, io, .{ .poll_contents = .fromRaw(size) });
        defer p.deinit(timed);
        var batch: Batch = .init(.{});
        defer batch.deinit(gpa);
        try p.add(timed, .fromRaw(0), watched, .{}, &batch);
        try p.scan(timed, &batch);
        try expect.equal(@as(usize, 0), batch.events.items.len);
        for ([_][]const u8{ "two", "six" }) |bytes| {
            batch.reset(gpa);
            try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = bytes });
            try p.scan(timed, &batch);
            try expect.equal(@as(usize, if (size == 3) 1 else 0), batch.events.items.len);
            for (batch.events.items) |event| {
                try expect.equal(lookout.Kind.modified, event.kind);
                try testing.expectEqualStrings(file_path, event.path);
            }
        }
        batch.reset(gpa);
        try p.scan(timed, &batch);
        try expect.equal(@as(usize, 0), batch.events.items.len);
    };
}

test "an untouched file past the hash cap is reported as written and once as it ages, and settles as one event" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    // Every stat holds the file's timestamps at 2 s: a write changes only
    // its size, and the clock alone decides when the entry stops being racy.
    const Fixed = struct {
        stamp_ns: i96 = 2 * std.time.ns_per_s,

        const L = shakedown.Layer(@This(), .{ .dirStatFile = stat });

        fn stat(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
            const l = L.of(userdata);
            var result = try dir.statFile(l.base, path, options);
            if (result.kind == .file) {
                result.mtime.nanoseconds = l.state.stamp_ns;
                result.ctime.nanoseconds = l.state.stamp_ns;
            }
            return result;
        }
    };
    const cap = @import("../Snapshot.zig").content_hash_cap;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const file_path = try std.Io.Dir.path.join(gpa, &.{ root, "big.bin" });
    defer gpa.free(file_path);

    for ([_]u32{ 0, 200 }) |settle_ms| {
        try tmp.dir.writeFile(io, .{ .sub_path = "big.bin", .data = "one" });
        // In the tick after the stamps': racy until the scan's clock reaches 6 s.
        var clock: shakedown.Clock = .init(io, .{ .real = .fromNanoseconds(3 * std.time.ns_per_s + 500 * std.time.ns_per_ms) });
        var fixed: Fixed.L = .init(clock.io(), .{});
        const timed = fixed.io();
        var p = try Poll.init(gpa, io, .{});
        defer p.deinit(timed);
        var batch: Batch = .init(.{ .settle = .fromMilliseconds(settle_ms) });
        defer batch.deinit(gpa);
        try p.add(timed, .fromRaw(0), root, .{}, &batch);
        try p.scan(timed, &batch);
        try expect.equal(@as(usize, 0), batch.events.items.len);

        // One write, past the cap; then nothing touches the file.
        const file = try tmp.dir.openFile(io, "big.bin", .{ .mode = .read_write });
        try file.setLength(io, cap + 1);
        file.close(io);

        var reports: usize = 0;
        var before_aging: usize = 0;
        for (0..40) |step| {
            if (step != 0) clock.advance(.fromMilliseconds(100));
            if (settle_ms == 0) batch.reset(gpa);
            try p.scan(timed, &batch);
            try batch.promote(gpa, timed);
            const here = batch.events.items.len;
            if (settle_ms == 0) {
                reports += here;
            } else {
                reports = here;
                // 3.5 s, and 100 ms a step: the scan at step 25 is the first at 6 s.
                if (step < 25) before_aging = here;
            }
            for (batch.events.items) |event| {
                try testing.expectEqualStrings(file_path, event.path);
                try expect.equal(lookout.Kind.modified, event.kind);
            }
        }
        if (settle_ms == 0) {
            // As written, and once as it ages: never a scan's worth between.
            try expect.equal(@as(usize, 2), reports);
        } else {
            // Held while nothing can say it settled, then one event.
            try expect.equal(@as(usize, 0), before_aging);
            try expect.equal(@as(usize, 1), reports);
        }
    }
}

/// Releases the watch tables and the directory handles they hold open.
pub fn deinit(p: *Poll, io: Io) void {
    p.tree.deinit(io);
    p.* = undefined;
}

/// Nothing waits to be asked again here: the next scan asks everything.
pub fn owes(_: *const Poll) bool {
    return false;
}

pub fn retry(_: *Poll, _: Io, _: *Batch) contract.PollError!void {}

/// No descriptor: this backend has nothing to wait on, so a program
/// cannot fold it into a wait loop of its own and must call
/// `lookout.Watcher.poll`.
pub fn fd(p: *const Poll) ?std.posix.fd_t {
    _ = p;
    return null;
}

/// How many paths this backend re-lists or re-stats on every tick. See
/// `lookout.Watcher.Stats`.
pub fn registrationCount(p: *const Poll) usize {
    return p.tree.nodes.count();
}

/// Registers `abs_path`, a copy of which the backend keeps.
pub fn add(
    p: *Poll,
    io: Io,
    id: WatchId,
    abs_path: []const u8,
    options: AddOptions,
    batch: *Batch,
) contract.AddError!void {
    var added: std.ArrayList(Tree.NodeId) = .empty;
    defer added.deinit(p.gpa);
    try p.tree.addWatch(io, id, abs_path, options, &added, batch);
}

/// Stops watching `id`.
pub fn remove(p: *Poll, io: Io, id: WatchId) void {
    p.tree.removeWatch(io, id);
}

/// Changes a watch's filter while retaining its root and snapshots.
pub fn refilter(p: *Poll, io: Io, id: WatchId, filter: lookout.Filter, batch: *Batch) contract.RefilterError!void {
    var added: std.ArrayList(Tree.NodeId) = .empty;
    defer added.deinit(p.gpa);
    try p.tree.refilter(io, id, filter, &added, batch);
}

/// Scans, then sleeps and scans again until the scan produces an event
/// `batch` did not already hold, `wakeup` is set, or `timeout` runs out.
/// The sleep is a wait on `wakeup` alone, so a wake ends it at once and a
/// cancellation does too.
pub fn wait(
    p: *Poll,
    io: Io,
    batch: *Batch,
    wakeup: *reactor.Wake,
    timeout: Io.Timeout,
) contract.PollError!void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const before = batch.revision;
    const until = timeout.toDeadline(io);

    while (true) {
        try p.scan(io, batch);
        if (batch.revision != before) return;
        if (timing.expired(io, until)) return;
        const tick = timing.soonest(io, until, timing.within(p.interval_ms));
        if (try timing.ready(io, &.{.{ .wake = wakeup }}, tick, protection) != null) return;
    }
}

/// Re-examines every watched path once.
///
/// Under cancel protection: a scan compares every directory with what it
/// held before and records the difference, and one stopped half way would
/// have taken some of the differences and not reported them. The sleep
/// between scans is where a cancellation ends this backend's wait; see
/// `Watcher.poll`.
///
/// A path that cannot be looked at is its own watch's loss, not the
/// others': it is reported `lookout.Kind.unwatched` and let go of, or, where
/// the refusal passes, `lookout.Kind.overflow` and looked at again by the
/// next scan. This one goes on. Only memory and a cancel end it.
pub fn scan(p: *Poll, io: Io, batch: *Batch) Tree.ScanError!void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    var unasked: std.array_hash_map.Auto(Tree.NodeId, void) = .empty;
    defer unasked.deinit(p.gpa);
    try p.checkRoots(io, batch, &unasked);

    // The node list is copied first: a scan can both add nodes, when a
    // recursive watch sees a new subdirectory, and drop them, when a
    // watched directory disappears.
    var ids: std.ArrayList(Tree.NodeId) = .empty;
    defer ids.deinit(p.gpa);
    try ids.appendSlice(p.gpa, p.tree.nodes.keys());

    var added: std.ArrayList(Tree.NodeId) = .empty;
    defer added.deinit(p.gpa);

    for (ids.items) |id| {
        if (unasked.contains(id)) continue;
        const role = (p.tree.nodes.get(id) orelse continue).role;
        switch (role) {
            .directory => try p.tree.rescanDirectory(io, id, batch, &added),
            .file => try p.tree.rescanFile(io, id, batch),
        }
    }
}

/// Reports a watch root that is no longer there, or that nothing can say
/// is, and stops watching below it.
///
/// A directory node is listed through the handle opened for it, and on
/// POSIX that handle outlives the name: the listing of a deleted
/// directory still succeeds and still says nothing changed, so the one
/// disappearance the comparison cannot see is the watch's own. The name
/// is what the caller asked for, so the name is what is checked -- one
/// `stat` per watch per tick, and one of the handle, which is nothing
/// beside the listing the tick is already doing. Another directory at the
/// name is not the one watched, which is as gone as if nothing had taken
/// its place, and is reported as the kernel's own notice of it is.
///
/// A move is reported as `lookout.Kind.removed` rather than
/// `lookout.Kind.renamed`, because a comparison of names cannot tell the
/// two apart. See `lookout.reportsRootMove`. A name that cannot be looked at
/// is `lookout.Kind.unwatched`, whether it stands not being known; one that
/// cannot be for the moment goes into `unasked`, for this scan to leave the
/// root as it is until the next asks again.
fn checkRoots(p: *Poll, io: Io, batch: *Batch, unasked: *std.array_hash_map.Auto(Tree.NodeId, void)) Tree.ScanError!void {
    const Gone = struct { id: WatchId, path: []u8, kind: lookout.Kind, target: Target, refusal: ?lookout.Refusal = null };
    var gone: std.ArrayList(Gone) = .empty;
    defer {
        for (gone.items) |item| p.gpa.free(item.path);
        gone.deinit(p.gpa);
    }

    for (p.tree.watches.keys(), p.tree.watches.values()) |id, watch| {
        // Only a watch that still has nodes: one already reported gone
        // keeps its id, and must not be reported twice.
        const node = p.tree.rootNode(id) orelse continue;
        var why: ?lookout.Refusal = null;
        const kind: lookout.Kind = if (Io.Dir.cwd().statFile(io, watch.root, .{ .follow_symlinks = false })) |named| kind: {
            if (try p.tree.rootStands(io, id, named)) continue;
            break :kind .removed;
        } else |err| switch (err) {
            error.FileNotFound, error.NotDir => .removed,
            error.Canceled => return error.Canceled,
            else => kind: {
                if (refusal.lasts(err)) {
                    why = .of(err);
                    break :kind .unwatched;
                }
                try p.tree.postpone(io, node, batch);
                try unasked.put(p.gpa, node, {});
                continue;
            },
        };
        const owned = try p.gpa.dupe(u8, watch.root);
        errdefer p.gpa.free(owned);
        try gone.append(p.gpa, .{
            .id = id,
            .path = owned,
            .kind = kind,
            .target = watch.target,
            .refusal = why,
        });
    }

    for (gone.items) |item| {
        if (item.refusal) |refused|
            try batch.unwatched(p.gpa, io, item.id, item.path, refused, item.target)
        else
            try batch.push(p.gpa, io, item.id, item.path, item.kind, item.target);
        p.tree.removeSubtree(io, item.id, item.path);
    }
}

test "a failed polling removal allocation releases its staged path" {
    const io = std.testing.io;
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "gone", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, "gone", testing.allocator);
    defer testing.allocator.free(root);
    var poll = try Poll.init(testing.allocator, io, .{});
    defer poll.deinit(io);
    var batch: Batch = .init(.{});
    defer batch.deinit(testing.allocator);
    try poll.add(io, .fromRaw(0), root, .{}, &batch);
    try tmp.dir.deleteFile(testing.io, "gone");

    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    poll.gpa = failing.allocator();
    var unasked: std.array_hash_map.Auto(Tree.NodeId, void) = .empty;
    defer unasked.deinit(testing.allocator);
    try expect.failure(error.OutOfMemory, poll.checkRoots(io, &batch, &unasked));
    try expect.equal(failing.allocated_bytes, failing.freed_bytes);
    try expect.equal(@as(usize, 0), batch.events.items.len);
    try expect.equal(@as(usize, 1), poll.registrationCount());
    poll.gpa = testing.allocator;
    try poll.checkRoots(io, &batch, &unasked);
    try expect.equal(@as(usize, 1), batch.events.items.len);
    try expect.equal(lookout.Kind.removed, batch.events.items[0].kind);
    try expect.equal(@as(usize, 0), poll.registrationCount());
}
