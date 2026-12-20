//! The watcher on a reactor runtime, where every wait a backend makes is
//! the runtime's own: a readiness operation of the task's loop that holds
//! no thread and that a cancellation ends.
//!
//! The suite proper runs on std's `Io.Threaded`, where the same waits take
//! reactor's fallback path. These hold the runtime path to the claims that
//! differ: a poll is woken, canceled and fed while its task is parked, and
//! none of it went to the fallback.

const std = @import("std");
const expect = @import("shakedown").expect;
const reactor = @import("reactor");
const lookout = @import("../lookout.zig");
const timeout = @import("timeout.zig");

const Watcher = lookout.Watcher;
const ms = timeout.ms;
const backends = timeout.backends;

/// A runtime with no thread of its own: the test's thread is the home
/// thread, and runs the task that polls whenever it waits in the `Io`.
const options: reactor.Runtime.Options = .{
    .workers = 0,
    .offload = .none,
    .stack_size = .fromRaw(4 << 20),
    .max_tasks = 64,
};

/// Builds and starts a runtime, or skips where this system has no evented
/// backend for it.
fn start(runtime: *reactor.Runtime) !void {
    runtime.init(std.testing.allocator, options) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    errdefer runtime.deinit();
    try runtime.start();
}

/// Sleeps `millis` on the test I/O from a thread the test started, which
/// nothing cancels.
fn nap(millis: i64) void {
    std.testing.io.sleep(.fromMilliseconds(millis), .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
}

/// A watched temporary directory on a runtime's `Io`.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    watcher: Watcher,

    fn init(io: std.Io, backend: lookout.Backend) !Fixture {
        const gpa = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
        errdefer gpa.free(root);
        var watcher: Watcher = try .init(gpa, io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        errdefer watcher.deinit(io);
        _ = try watcher.add(io, root, .{});
        return .{ .tmp = tmp, .root = root, .watcher = watcher };
    }

    fn deinit(f: *Fixture, io: std.Io) void {
        f.watcher.deinit(io);
        std.testing.allocator.free(f.root);
        f.tmp.cleanup();
        f.* = undefined;
    }
};

fn pollOnce(io: std.Io, watcher: *Watcher) Watcher.PollError!usize {
    return (try watcher.poll(io, .none)).len;
}

test "a poll parked on a runtime is fed by a change made on another thread" {
    for (backends) |backend| {
        var runtime: reactor.Runtime = undefined;
        try start(&runtime);
        defer runtime.deinit();
        const io = runtime.io();
        var f = try Fixture.init(io, backend);
        defer f.deinit(io);

        // The write comes after the first poll's wait has run out, so the
        // poll that is fed is one parked again. It sets `done` once written
        // or failed.
        const Writer = struct {
            dir: std.Io.Dir,
            failed: ?std.Io.Dir.WriteFileError = null,
            done: std.atomic.Value(bool) = .init(false),

            const Self = @This();

            fn run(writer: *Self) void {
                defer writer.done.store(true, .release);
                nap(300);
                writer.dir.writeFile(std.testing.io, .{ .sub_path = "fed.txt", .data = "x" }) catch |err| {
                    writer.failed = err;
                };
            }
        };
        const before = reactor.fallbacks();
        var writer: Writer = .{ .dir = f.tmp.dir };
        const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
        defer {
            thread.join();
        }

        // Polls until the write is done, which the writer bounds, and only
        // then by the backend's bound: a Pace counts from a change already
        // made, and one started before the write ended on poll's first
        // empty scan, the write still to come (macOS ReleaseSafe, lookout
        // run 45669860237).
        var seen = false;
        while (!seen and !writer.done.load(.acquire)) {
            for (try f.watcher.poll(io, ms(200))) |event| {
                if (std.mem.endsWith(u8, event.path, "fed.txt")) seen = true;
            }
        }
        var pace: timeout.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(seen)) {
            for (try pace.poll(io, ms(200))) |event| {
                if (std.mem.endsWith(u8, event.path, "fed.txt")) seen = true;
            }
        }
        try timeout.seen(&f.watcher, seen);
        if (writer.failed) |err| return err;
        // Every wait was the runtime's own.
        try expect.equal(before, reactor.fallbacks());
    }
}

test "a poll parked on a runtime is canceled while it waits" {
    for (backends) |backend| {
        // A completion port is waited on by a call nothing can interrupt.
        if (backend == .windows) continue;
        var runtime: reactor.Runtime = undefined;
        try start(&runtime);
        defer runtime.deinit();
        const io = runtime.io();
        var f = try Fixture.init(io, backend);
        defer f.deinit(io);

        const before = reactor.fallbacks();
        var future = try io.concurrent(pollOnce, .{ io, &f.watcher });
        try io.sleep(.fromMilliseconds(30), .awake);
        try expect.failure(error.Canceled, future.cancel(io));
        try expect.equal(before, reactor.fallbacks());

        // Nothing was lost to it: the watcher goes on.
        try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "after.txt", .data = "x" });
        var seen = false;
        var pace: timeout.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(seen)) {
            for (try pace.poll(io, ms(200))) |event| {
                if (std.mem.endsWith(u8, event.path, "after.txt")) seen = true;
            }
        }
        try timeout.seen(&f.watcher, seen);
    }
}

test "a poll parked on a runtime is woken from another thread" {
    for (backends) |backend| {
        var runtime: reactor.Runtime = undefined;
        try start(&runtime);
        defer runtime.deinit();
        const io = runtime.io();
        var f = try Fixture.init(io, backend);
        defer f.deinit(io);

        const Waker = struct {
            fn run(watcher: *Watcher) void {
                nap(100);
                watcher.wake();
            }
        };
        const before = reactor.fallbacks();
        const thread = try std.Thread.spawn(.{}, Waker.run, .{&f.watcher});
        defer thread.join();
        try expect.equal(@as(usize, 0), (try f.watcher.poll(io, .none)).len);
        try expect.equal(before, reactor.fallbacks());
    }
}

/// Polls on its task until `stop` is set: the watcher's owner, while
/// another task on the same runtime asks `sync`.
fn pollUntil(io: std.Io, watcher: *Watcher, stop: *const std.atomic.Value(bool)) Watcher.PollError!void {
    while (!stop.load(.acquire)) _ = try watcher.poll(io, ms(20));
}

test "sync asked from one task is answered by a poll on another, on a runtime with one thread" {
    // `sync` waits in the `Io` for the poll to see its file; with no worker
    // a wait that held the thread would leave the poll no turn, and the
    // sync would run out. The poll backend: no system delivery in the way.
    var runtime: reactor.Runtime = undefined;
    try start(&runtime);
    defer runtime.deinit();
    const io = runtime.io();
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var watcher: Watcher = try .init(gpa, io, .{ .backend = .poll, .history = 100, .poll_interval = .fromMilliseconds(20) });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{ .recursive = true });
    const before = watcher.clock(io).?;
    var stop: std.atomic.Value(bool) = .init(false);
    var polling = try io.concurrent(pollUntil, .{ io, &watcher, &stop });
    defer {
        stop.store(true, .release);
        watcher.wake();
        polling.await(io) catch |err| std.debug.panic("the polling task failed: {t}", .{err});
    }
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "a" });
    try watcher.sync(io, root, ms(30_000));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const changes = (try watcher.since(io, arena, id, before)).?;
    const written = try std.Io.Dir.path.join(arena, &.{ root, "a.zig" });
    var found = false;
    for (changes.paths) |change| found = found or std.mem.eql(u8, change.path, written);
    try std.testing.expect(found);
}
