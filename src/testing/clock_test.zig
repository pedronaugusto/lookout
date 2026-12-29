//! The watcher's history, on every backend: `clock`, `since` and `sync`
//! asked from one thread while another polls, as a program answering
//! git's file-monitor question asks them.

const std = @import("std");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const Io = std.Io;

const lookout = @import("../lookout.zig");
const shared = @import("timeout.zig");
const ms = shared.ms;
const Watcher = lookout.Watcher;

/// The thread that owns the watcher while the test asks it questions:
/// polls until told to stop, and notes any of `sync`'s files it is handed.
const Poller = struct {
    watcher: *Watcher,
    stopping: std.atomic.Value(bool) = .init(false),
    leaked: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(p: *Poller) void {
        const io = std.testing.io;
        while (!p.stopping.load(.acquire)) {
            const events = p.watcher.poll(io, .none) catch {
                p.failed.store(true, .release);
                return;
            };
            for (events) |event| {
                if (std.mem.find(u8, event.path, ".lookout-sync-") != null) p.leaked.store(true, .release);
            }
        }
    }

    fn stop(p: *Poller, thread: std.Thread) void {
        p.stopping.store(true, .release);
        p.watcher.wake();
        thread.join();
    }
};

fn holds(changes: lookout.Changes, wanted: []const u8) bool {
    for (changes.paths) |c| if (std.mem.eql(u8, c.path, wanted)) return true;
    return false;
}

test "sync returns whatever kinds were chosen, and since answers for those" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    for (shared.backends) |backend| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "gone.txt", .data = "a" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        var watcher = try Watcher.init(gpa, io, .{
            .backend = backend,
            .history = 1000,
            .latency = .fromMilliseconds(5),
            .poll_interval = .fromMilliseconds(20),
            .kinds = .{ .created = true, .modified = false, .removed = false, .renamed = false, .attributes = false },
        });
        defer watcher.deinit(io);
        const id = try watcher.add(io, root, .{ .recursive = true });
        try shared.drain(&watcher, io);
        const start = watcher.clock(io).?;

        var poller: Poller = .{ .watcher = &watcher };
        const thread = try std.Thread.spawn(.{}, Poller.run, .{&poller});
        defer poller.stop(thread);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try tmp.dir.deleteFile(io, "gone.txt");
        try tmp.dir.writeFile(io, .{ .sub_path = "made.txt", .data = "a" });
        try watcher.sync(io, root, .none);
        const answer = (try watcher.since(io, arena, id, start)).?;
        try testing.expect(holds(answer, try Io.Dir.path.join(arena, &.{ root, "made.txt" })));
        try testing.expect(!holds(answer, try Io.Dir.path.join(arena, &.{ root, "gone.txt" })));
    }
}

test "since answers what changed after a clock, and sync makes it reach a write just made" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    for (shared.backends) |backend| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "sub");
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        var watcher = try Watcher.init(gpa, io, .{
            .backend = backend,
            .history = 1000,
            .latency = .fromMilliseconds(5),
            .poll_interval = .fromMilliseconds(20),
        });
        defer watcher.deinit(io);
        const id = try watcher.add(io, root, .{ .recursive = true });
        try shared.drain(&watcher, io);
        const start = watcher.clock(io).?;

        var poller: Poller = .{ .watcher = &watcher };
        const thread = try std.Thread.spawn(.{}, Poller.run, .{&poller});
        var stopped = false;
        defer if (!stopped) poller.stop(thread);

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        try tmp.dir.writeFile(io, .{ .sub_path = "sub/a.txt", .data = "a" });
        try watcher.sync(io, root, .none);
        const first = (try watcher.since(io, arena, id, start)).?;
        const a = try Io.Dir.path.join(arena, &.{ root, "sub", "a.txt" });
        try testing.expect(holds(first, a));

        try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b" });
        try watcher.sync(io, root, .none);
        const second = (try watcher.since(io, arena, id, first.clock)).?;
        const b = try Io.Dir.path.join(arena, &.{ root, "b.txt" });
        try testing.expect(holds(second, b));
        try testing.expect(!holds(second, a));
        // The earlier clock still answers for both.
        const both = (try watcher.since(io, arena, id, start)).?;
        try testing.expect(holds(both, a) and holds(both, b));

        // A sync into a directory no watch reports gives up.
        var outside = testing.tmpDir(.{});
        defer outside.cleanup();
        const elsewhere = try outside.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(elsewhere);
        try expect.failure(error.SyncTimeout, watcher.sync(io, elsewhere, ms(50)));

        poller.stop(thread);
        stopped = true;
        try testing.expect(!poller.failed.load(.acquire));
        try testing.expect(!poller.leaked.load(.acquire));
        for (both.paths) |c| try testing.expect(std.mem.find(u8, c.path, ".lookout-sync-") == null);
    }
}

test "since names a change that settle still holds back when sync returns" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    for (shared.backends) |backend| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "held.txt", .data = "before" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        var watcher = try Watcher.init(gpa, io, .{
            .backend = backend,
            .history = 1000,
            .latency = .fromMilliseconds(5),
            .poll_interval = .fromMilliseconds(20),
            // Far past what the test takes: the change is held to its end.
            .settle = .fromSeconds(600),
        });
        defer watcher.deinit(io);
        const id = try watcher.add(io, root, .{});
        try shared.drain(&watcher, io);
        const start = watcher.clock(io).?;

        var poller: Poller = .{ .watcher = &watcher };
        const thread = try std.Thread.spawn(.{}, Poller.run, .{&poller});
        defer poller.stop(thread);

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        try tmp.dir.writeFile(io, .{ .sub_path = "held.txt", .data = "after, and longer" });
        try watcher.sync(io, root, .none);
        // Null, which says look at everything, would be an answer too.
        const changes = try watcher.since(io, arena, id, start) orelse continue;
        try testing.expect(holds(changes, try Io.Dir.path.join(arena, &.{ root, "held.txt" })));
    }
}

test "sync reaches a watch through any spelling of a directory in it" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    for (shared.backends) |backend| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "real/sub");
        try tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });
        const top = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(top);
        const link = try Io.Dir.path.join(gpa, &.{ top, "link" });
        defer gpa.free(link);
        var watcher = try Watcher.init(gpa, io, .{
            .backend = backend,
            .history = 1000,
            .latency = .fromMilliseconds(5),
            .poll_interval = .fromMilliseconds(20),
        });
        defer watcher.deinit(io);
        const id = try watcher.add(io, link, .{ .recursive = true });
        try shared.drain(&watcher, io);
        const start = watcher.clock(io).?;

        var poller: Poller = .{ .watcher = &watcher };
        const thread = try std.Thread.spawn(.{}, Poller.run, .{&poller});
        defer poller.stop(thread);

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        try tmp.dir.writeFile(io, .{ .sub_path = "real/sub/a.txt", .data = "a" });
        try watcher.sync(io, try Io.Dir.path.join(arena, &.{ link, "sub" }), .none);
        const changes = (try watcher.since(io, arena, id, start)).?;
        try testing.expect(holds(changes, try Io.Dir.path.join(arena, &.{ top, "real", "sub", "a.txt" })));
    }
}

test "since is null once a watch that waited for its path through a link has stopped" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    for (shared.backends) |backend| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "real/dir");
        const top = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(top);
        const asked = try Io.Dir.path.join(gpa, &.{ top, "link", "dir" });
        defer gpa.free(asked);
        const found = try Io.Dir.path.join(gpa, &.{ top, "real", "dir" });
        defer gpa.free(found);
        var watcher = try Watcher.init(gpa, io, .{
            .backend = backend,
            .history = 1000,
            .poll_interval = .fromMilliseconds(20),
        });
        defer watcher.deinit(io);
        const id = try shared.add(&watcher, io, asked, .{ .pending = true });
        try tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });
        try awaitKind(&watcher, .created, found);
        try shared.drain(&watcher, io);

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const standing = watcher.clock(io).?;
        try testing.expect(try watcher.since(io, arena, id, standing) != null);
        try tmp.dir.deleteDir(io, "real/dir");
        try awaitKind(&watcher, .removed, found);
        try testing.expect(try watcher.since(io, arena, id, standing) == null);
        try testing.expect(try watcher.since(io, arena, id, watcher.clock(io).?) == null);
    }
}

fn awaitKind(watcher: *Watcher, kind: lookout.Kind, path: []const u8) !void {
    var seen = false;
    var pace: shared.Pace = try .start(watcher);
    defer pace.end();
    while (try pace.until(seen)) {
        for (try pace.poll(std.testing.io, ms(200))) |event| {
            if (event.kind == kind and std.mem.eql(u8, event.path, path)) seen = true;
        }
    }
    try shared.seen(watcher, seen);
}

test "a sync no poll answers times out and leaves no file behind" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var watcher = try Watcher.init(gpa, io, .{ .history = 10 });
    defer watcher.deinit(io);
    _ = try watcher.add(io, root, .{});
    try expect.failure(error.SyncTimeout, watcher.sync(io, root, ms(20)));
    var it = tmp.dir.iterate();
    try testing.expect(try it.next(io) == null);
    try expect.failure(error.RelativePath, watcher.sync(io, "relative", ms(20)));
    // What the timed-out sync wrote and removed is never handed out.
    var pace: shared.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.running()) {
        for (try pace.poll(io, ms(200))) |event| try testing.expect(std.mem.find(u8, event.path, ".lookout-sync-") == null);
    }
}

test "a cancel that lands as sync deletes its file leaves none behind" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var watcher = try Watcher.init(gpa, io, .{ .history = 10 });
    defer watcher.deinit(io);
    _ = try watcher.add(io, root, .{});
    const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirDeleteFile, .n = 1 } },
        .fault = .cancel,
    }} });
    defer fio.deinit();
    try expect.failure(error.SyncTimeout, watcher.sync(fio.io(), root, ms(20)));
    var it = tmp.dir.iterate();
    try testing.expect(try it.next(io) == null);
}

test "a watcher without a history has no clock and answers nothing" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var watcher = try Watcher.init(gpa, io, .{});
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{});
    try testing.expect(watcher.clock(io) == null);
    try testing.expect(try watcher.since(io, gpa, id, .{ .epoch = 0, .tick = 0 }) == null);
    try expect.failure(error.NoHistory, watcher.sync(io, root, ms(20)));
}
