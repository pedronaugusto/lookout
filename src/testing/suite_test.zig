//! One suite, run once per backend this target can execute.
//!
//! The point of the repetition is the package's central claim: a program
//! written against `lookout.Watcher` sees the same events whichever
//! mechanism is underneath. A behaviour that only the kernel backend has
//! is a behaviour a caller cannot rely on, so it does not belong in the
//! contract, and the way to keep it out is to hold the `poll` backend to
//! the same assertions on the same machine.

const std = @import("std");
const expect = @import("shakedown").expect;
const wait = @import("timeout.zig");
const builtin = @import("builtin");
const lookout = @import("../lookout.zig");
const trace = @import("../trace.zig");
const timing = @import("../timing.zig");
const ms = @import("timeout.zig").ms;
const backends = @import("timeout.zig").backends;
const shakedown = @import("shakedown");
const records = @import("../backend/fsevents/records.zig");

const Kind = lookout.Kind;
const Watcher = lookout.Watcher;

/// Sleeps `ms` on the test I/O from a thread the test started. Only a
/// cancellation cuts a sleep short, and nothing cancels these threads; a
/// nap cut short would only make its loop look at its condition sooner.
fn nap(millis: i64) void {
    std.testing.io.sleep(.fromMilliseconds(millis), .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
}

/// A temporary directory, a watcher, and the plumbing to ask it questions.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    /// What every call on `watcher` goes through.
    io: std.Io,
    watcher: Watcher,
    /// `Event.from` of the last event `expectEvents` matched, copied
    /// before the next poll invalidates it.
    seen_from: ?[]u8,

    fn init(backend: lookout.Backend) !Fixture {
        // A short interval keeps the poll backend's latency in the same
        // order as the kernel backends' so one timeout fits both.
        return initOptions(.{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
    }

    fn initOptions(options: lookout.Watcher.Options) !Fixture {
        return initIo(std.testing.io, options);
    }

    fn initIo(io: std.Io, options: lookout.Watcher.Options) !Fixture {
        const gpa = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();

        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);

        trace.log("suite fixture open backend={s} root={s}", .{ @tagName(options.backend), root });
        return .{
            .tmp = tmp,
            .root = root,
            .io = io,
            .watcher = try .init(gpa, io, options),
            .seen_from = null,
        };
    }

    fn deinit(f: *Fixture) void {
        trace.log("suite fixture close root={s}", .{f.root});
        f.watcher.deinit(f.io);
        if (f.seen_from) |from| std.testing.allocator.free(from);
        std.testing.allocator.free(f.root);
        f.tmp.cleanup();
        f.* = undefined;
    }

    fn write(f: *Fixture, sub_path: []const u8, data: []const u8) !void {
        trace.log("suite write {s}/{s} ({d} bytes)", .{ f.root, sub_path, data.len });
        try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = data });
    }

    fn overwrite(f: *Fixture, sub_path: []const u8, data: []const u8) !void {
        const file = try f.tmp.dir.openFile(std.testing.io, sub_path, .{ .mode = .read_write });
        defer file.close(std.testing.io);
        try file.writePositionalAll(std.testing.io, data, 0);
    }

    /// The absolute path an event for `sub_path` will carry.
    ///
    /// The suite writes its sub-paths with `/`, which is not what an
    /// event carries on Windows: a path is spelled with the platform's
    /// separator all the way down, so the expectation has to be built
    /// component by component rather than by pasting the two together.
    fn path(f: *Fixture, sub_path: []const u8) ![]u8 {
        const gpa = std.testing.allocator;
        var parts: std.ArrayList([]const u8) = .empty;
        defer parts.deinit(gpa);
        try parts.append(gpa, f.root);
        var it = std.mem.splitScalar(u8, sub_path, '/');
        while (it.next()) |part| try parts.append(gpa, part);
        return std.Io.Dir.path.join(gpa, parts.items);
    }

    /// One event the suite is waiting for.
    const Want = struct { sub_path: []const u8, kind: Kind };

    /// Polls until `sub_path` is reported with `kind`, or gives up.
    ///
    /// Waiting for a specific event rather than for a fixed time is what
    /// makes the suite the same on a fast kernel backend and on a backend
    /// that only looks every 20 ms.
    fn expectEvent(f: *Fixture, sub_path: []const u8, kind: Kind) !void {
        return f.expectEvents(&.{.{ .sub_path = sub_path, .kind = kind }});
    }

    /// Polls until every one of `wants` has been reported, or gives up.
    ///
    /// One call rather than one per event, because a single poll can
    /// return several of them and the caller must not throw the rest
    /// away: one rename is a removal and a creation in the same window.
    fn expectEvents(f: *Fixture, wants: []const Want) !void {
        const gpa = std.testing.allocator;
        const paths = try gpa.alloc([]u8, wants.len);
        defer {
            for (paths) |p| gpa.free(p);
            gpa.free(paths);
        }
        for (wants, paths) |want, *p| p.* = try f.path(want.sub_path);

        const seen = try gpa.alloc(bool, wants.len);
        defer gpa.free(seen);
        @memset(seen, false);

        for (wants, paths) |want, p| {
            trace.log("suite want {s} {s}", .{ @tagName(want.kind), p });
        }

        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(std.mem.allEqual(bool, seen, true))) {
            for (try pace.poll(f.io, ms(200))) |event| {
                trace.log("suite saw {s} {s}", .{ @tagName(event.kind), event.path });
                for (wants, paths, seen) |want, p, *hit| {
                    if (event.kind != want.kind or !std.mem.eql(u8, event.path, p)) continue;
                    hit.* = true;
                    if (event.from) |from| {
                        if (f.seen_from) |old| gpa.free(old);
                        f.seen_from = try gpa.dupe(u8, from);
                    }
                }
            }
            if (std.mem.allEqual(bool, seen, true)) return;
        }
        for (wants, paths, seen) |want, p, hit| {
            if (!hit) {
                trace.log("suite MISSED {s} {s}", .{ @tagName(want.kind), p });
                std.debug.print("no {s} event for {s}\n", .{ @tagName(want.kind), p });
            }
        }
        return wait.missed(&f.watcher);
    }

    /// Drains whatever is pending so the next assertion starts clean.
    fn settle(f: *Fixture) !void {
        try wait.drain(&f.watcher, f.io);
    }

    /// Polls until the system is past everything caused before
    /// (`wait.Pace`), failing on anything reported.
    fn expectQuiet(f: *Fixture) !void {
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.running()) try expect.equal(@as(usize, 0), (try pace.poll(f.io, ms(200))).len);
    }
};

test "every write immediately after add returns is reported" {
    for (backends) |backend| {
        for (0..200) |attempt| {
            var f = try Fixture.initOptions(.{
                .backend = backend,
                .poll_interval = .fromMilliseconds(20),
                .latency = .fromMilliseconds(0),
            });
            defer f.deinit();
            const file_watch = attempt % 3 == 1;
            const recursive = attempt % 3 == 2;
            const name = if (recursive) "sub/immediate.txt" else "immediate.txt";
            if (recursive) try f.tmp.dir.createDirPath(std.testing.io, "sub");
            if (file_watch) try f.write(name, "before");
            const target = try f.path(name);
            defer std.testing.allocator.free(target);
            _ = try wait.add(&f.watcher, f.io, if (file_watch) target else f.root, .{ .recursive = recursive });
            // No settling poll or sleep may separate registration and writing.
            if (file_watch) try f.overwrite(name, "after") else try f.write(name, "one");
            f.expectEvent(name, if (file_watch) .modified else .created) catch |err| {
                std.debug.print("{s}: immediate write missing on registration {d}\n", .{ @tagName(backend), attempt });
                return err;
            };
        }
    }
}

test "a fresh watch reports nothing that was already there as new" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("a.txt", "one");
        try f.tmp.dir.createDirPath(std.testing.io, "sub");
        try f.write("sub/deep.txt", "two");

        _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });

        // A watch is about what changes from now on, so nothing that was
        // there when it was taken may arrive as a creation, and the
        // watched directory itself is not news at all. On a backend that
        // is handed accumulated flags rather than a sequence of facts,
        // that is the harder half of the contract.
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.running()) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(event.kind != .created);
                try std.testing.expect(!std.mem.eql(u8, event.path, f.root));
            }
        }
    }
}

/// Walks what a watcher's new FSEvents watches are to know, as its next
/// polls would: a checkpoint is taken only once they are.
fn seeded(watcher: *Watcher, io: std.Io) !void {
    if (comptime @hasField(@TypeOf(watcher.impl), "fsevents")) {
        if (watcher.impl == .fsevents) try watcher.impl.fsevents.seedWhole(io, &watcher.batch);
    }
}

test "a file appearing in a watched directory is created" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{});

        try f.write("a.txt", "one");
        try f.expectEvent("a.txt", .created);
    }
}

test "a file written in a watched directory is modified" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("a.txt", "one");
        _ = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.settle();

        try f.write("a.txt", "one and two");
        try f.expectEvent("a.txt", .modified);
    }
}

test "a file deleted from a watched directory is removed" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("a.txt", "one");
        _ = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.settle();

        try f.tmp.dir.deleteFile(std.testing.io, "a.txt");
        try f.expectEvent("a.txt", .removed);
    }
}

test "a rename is reported in the shape the backend documents" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("before.txt", "one");
        _ = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.settle();

        try f.tmp.dir.rename("before.txt", f.tmp.dir, "after.txt", std.testing.io);

        // The two shapes describe the same thing happening. Which one a
        // backend produces is `lookout.pairsRenames`, and it is asserted
        // rather than accepted either way: a table in the README nobody
        // checks is a table that goes stale.
        if (lookout.pairsRenames(backend)) {
            try f.expectEvents(&.{.{ .sub_path = "after.txt", .kind = .renamed }});
            const from = try f.path("before.txt");
            defer std.testing.allocator.free(from);
            try std.testing.expectEqualStrings(from, f.seen_from.?);
        } else {
            try f.expectEvents(&.{
                .{ .sub_path = "before.txt", .kind = .removed },
                .{ .sub_path = "after.txt", .kind = .created },
            });
        }
    }
}

test "a file saved by a rename and then deleted is reported gone at once, in a long wait" {
    // An editor saves by writing a new file and renaming it over the old
    // one; the file is later deleted. FSEvents keeps a path's flags, so the
    // deletion arrives as a rename half with no partner, which is held for
    // one. A wait with no deadline of its own must still decide it within
    // the pairing grace, not when the next unrelated change comes.
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("next.md", "one");
        _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });
        try f.settle();

        try f.write("next.new", "two");
        try f.tmp.dir.rename("next.new", f.tmp.dir, "next.md", std.testing.io);
        try f.settle();

        try f.tmp.dir.deleteFile(std.testing.io, "next.md");
        const gone = try f.path("next.md");
        defer std.testing.allocator.free(gone);
        var seen = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(seen)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                if (std.mem.eql(u8, event.path, gone) and (event.kind == .removed or event.kind == .renamed)) seen = true;
            }
        }
        try wait.seen(&f.watcher, seen);
    }
}

test "a file moved out of the watch is reported gone in a wait with no deadline" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDir(std.testing.io, "watched", .default_dir);
        try f.write("watched/a.txt", "one");
        const root = try f.path("watched");
        defer std.testing.allocator.free(root);
        _ = try wait.add(&f.watcher, f.io, root, .{ .recursive = true });
        try f.settle();

        // Ends the wait of a watcher that keeps the move to itself.
        const Waker = struct {
            watcher: *Watcher,
            done: std.atomic.Value(bool) = .init(false),
            const Self = @This();

            fn run(self: *Self) void {
                for (0..100) |_| {
                    if (self.done.load(.acquire)) return;
                    nap(100);
                }
                self.watcher.wake();
            }
        };
        var waker: Waker = .{ .watcher = &f.watcher };
        const thread = try std.Thread.spawn(.{}, Waker.run, .{&waker});
        defer {
            waker.done.store(true, .release);
            thread.join();
        }

        try f.tmp.dir.rename("watched/a.txt", f.tmp.dir, "b.txt", std.testing.io);
        const gone = try f.path("watched/a.txt");
        defer std.testing.allocator.free(gone);
        var seen = false;
        // The first wait may end with the directory's own change alone.
        while (!seen) {
            const events = try f.watcher.poll(f.io, .none);
            if (events.len == 0) break;
            for (events) |event| {
                if (std.mem.eql(u8, event.path, gone) and (event.kind == .removed or event.kind == .renamed)) seen = true;
            }
        }
        try wait.seen(&f.watcher, seen);
    }
}

/// Include lists naming one file, as a program watching its settings
/// writes them. The second is the same list spelled so that a name it
/// excludes is still walked into, which is the shape that reaches a
/// backend's rename pairing with the excluded half still attached.
const settings_filters = [_]lookout.Filter{
    .{ .only = &.{"settings.toml"} },
    .{ .only = &.{"**/*.toml"} },
};

/// Polls until `sub_path` is reported with `kind`, or with any kind when
/// `kind` is `null`, and then until the watcher is quiet, failing on any
/// event that names `never` as its path or as where it came from.
fn expectWithout(f: *Fixture, sub_path: []const u8, kind: ?Kind, never: []const u8) !void {
    const gpa = std.testing.allocator;
    const wanted = try f.path(sub_path);
    defer gpa.free(wanted);
    const excluded = try f.path(never);
    defer gpa.free(excluded);

    // The whole pace, past the wanted event too: what names `never` may come after it.
    var seen = false;
    var pace: wait.Pace = try .start(&f.watcher);
    defer pace.end();
    while (try pace.past(seen)) {
        for (try pace.poll(f.io, ms(200))) |event| {
            trace.log("suite saw {s} {s}", .{ @tagName(event.kind), event.path });
            try std.testing.expect(!std.mem.eql(u8, event.path, excluded));
            if (event.from) |from| try std.testing.expect(!std.mem.eql(u8, from, excluded));
            const matches = if (kind) |k| event.kind == k else true;
            if (matches and std.mem.eql(u8, event.path, wanted)) seen = true;
        }
    }
    if (!seen) {
        const name = if (kind) |k| @tagName(k) else "any";
        std.debug.print("no {s} event for {s}\n", .{ name, wanted });
        return wait.missed(&f.watcher);
    }
}

/// What a name renamed over from a name the watch does not see is
/// reported as. Where renames are paired, it is a rename in from outside
/// and so `created`. Where they are not, the backend learns of it from a
/// listing and a vnode that went, and says look again in whichever of
/// the shapes that gives: `modified` from the listing, `removed` from the
/// file that was replaced.
fn renamedOver(backend: lookout.Backend) ?Kind {
    return if (lookout.pairsRenames(backend)) .created else null;
}

test "a directory the filter leaves out goes unreported when it changes, is deleted or is moved" {
    const io = std.testing.io;
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        for ([_][]const u8{ "changed", "deleted", "moved" }) |name| try f.tmp.dir.createDirPath(io, name);
        // Each is watched all the same, for the names below it the filter keeps.
        _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true, .filter = .{ .only = &.{"**/*.zig"} } });
        try f.settle();

        if (builtin.target.os.tag != .windows) try f.tmp.dir.setFilePermissions(io, "changed", .fromMode(0o700), .{});
        try f.tmp.dir.deleteDir(io, "deleted");
        try f.tmp.dir.rename("moved", f.tmp.dir, "again", io);
        try f.write("changed/kept.zig", "x");

        const kept = try f.path("changed/kept.zig");
        defer std.testing.allocator.free(kept);
        var seen = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.past(seen)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expectEqualStrings(kept, event.path);
                seen = true;
            }
        }
        try wait.seen(&f.watcher, seen);
    }
}

test "a file saved by renaming another name over it is reported through an include list" {
    // An editor saves by writing a new name and renaming it over the old
    // one, and a program watching its settings names the one file it
    // wants. The temporary name is outside what the watch is about, so
    // the rename is one in from outside: the watched name is a new file.
    for (backends) |backend| {
        for (settings_filters) |filter| {
            var f = try Fixture.init(backend);
            defer f.deinit();
            try f.write("settings.toml", "one");
            _ = try wait.add(&f.watcher, f.io, f.root, .{ .filter = filter });
            try f.settle();

            try f.write("settings.new", "one and two");
            try f.tmp.dir.rename("settings.new", f.tmp.dir, "settings.toml", std.testing.io);

            try expectWithout(&f, "settings.toml", renamedOver(backend), "settings.new");
        }
    }
}

test "a watched file renamed to a name an include list leaves out is removed" {
    for (backends) |backend| {
        for (settings_filters) |filter| {
            var f = try Fixture.init(backend);
            defer f.deinit();
            try f.write("settings.toml", "one");
            _ = try wait.add(&f.watcher, f.io, f.root, .{ .filter = filter });
            try f.settle();

            try f.tmp.dir.rename("settings.toml", f.tmp.dir, "settings.old", std.testing.io);
            try expectWithout(&f, "settings.toml", .removed, "settings.old");
        }
    }
}

test "a file renamed in from outside the watch over a watched one is created" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "watched");
        try f.write("watched/a.txt", "one");
        try f.write("outside.txt", "one and two");
        const watched = try f.path("watched");
        defer std.testing.allocator.free(watched);
        _ = try wait.add(&f.watcher, f.io, watched, .{});
        try f.settle();

        try f.tmp.dir.rename("outside.txt", f.tmp.dir, "watched/a.txt", std.testing.io);

        try expectWithout(&f, "watched/a.txt", renamedOver(backend), "outside.txt");
    }
}

test "a file renamed out of the watch is removed" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "watched");
        try f.write("watched/a.txt", "one");
        const watched = try f.path("watched");
        defer std.testing.allocator.free(watched);
        _ = try wait.add(&f.watcher, f.io, watched, .{});
        try f.settle();

        try f.tmp.dir.rename("watched/a.txt", f.tmp.dir, "outside.txt", std.testing.io);
        try expectWithout(&f, "watched/a.txt", .removed, "outside.txt");
    }
}

test "inotify does not pair a move across separate watches" {
    if (!lookout.supported(.inotify)) return error.SkipZigTest;

    var f = try Fixture.init(.inotify);
    defer f.deinit();
    try f.tmp.dir.createDirPath(std.testing.io, "a");
    try f.tmp.dir.createDirPath(std.testing.io, "b");
    try f.write("a/file.txt", "one");

    const gpa = std.testing.allocator;
    const a = try f.path("a");
    defer gpa.free(a);
    const b = try f.path("b");
    defer gpa.free(b);
    const old = try f.path("a/file.txt");
    defer gpa.free(old);
    const new = try f.path("b/file.txt");
    defer gpa.free(new);

    const a_id = try wait.add(&f.watcher, f.io, a, .{});
    const b_id = try wait.add(&f.watcher, f.io, b, .{});
    try f.settle();
    try f.tmp.dir.rename("a/file.txt", f.tmp.dir, "b/file.txt", std.testing.io);

    var removed = false;
    var created = false;
    var pace: wait.Pace = try .start(&f.watcher);
    defer pace.end();
    while (try pace.until(removed and created)) {
        for (try pace.poll(f.io, ms(200))) |event| {
            try std.testing.expect(event.kind != .renamed);
            if (event.id == a_id and event.kind == .removed and std.mem.eql(u8, event.path, old)) {
                removed = true;
            }
            if (event.id == b_id and event.kind == .created and std.mem.eql(u8, event.path, new)) {
                created = true;
            }
        }
    }
    if (!(removed and created)) return wait.missed(&f.watcher);
    try std.testing.expect(removed);
    try std.testing.expect(created);
}

test "settling holds a modification back until the writing stops" {
    // Only the clock is replaced. poll(0) scans synchronously, so this
    // test never sleeps or races a kernel notification. The test thread
    // owns and moves the time, in milliseconds from 1,000.
    var clock: shakedown.Clock = .init(std.testing.io, .{});
    const io = clock.io();
    const at = struct {
        fn at(c: *shakedown.Clock, milliseconds: i64) void {
            c.advanceTo(.fromNanoseconds(milliseconds * std.time.ns_per_ms));
        }
    }.at;
    var f = try Fixture.initIo(io, .{
        .backend = .poll,
        .settle = .fromMilliseconds(400),
        .latency = .fromMilliseconds(0),
    });
    defer f.deinit();
    try f.write("a.txt", "one");
    const id = try wait.add(&f.watcher, f.io, f.root, .{});
    try expect.equal(@as(usize, 0), (try f.watcher.poll(f.io, ms(0))).len);

    const wanted = try f.path("a.txt");
    defer std.testing.allocator.free(wanted);

    // Keep writing past the first write's deadline. Different lengths
    // make every write observable without relying on filesystem timestamps.
    const chunks = [_][]const u8{ "two.", "three..", "four....", "five....." };
    const first_write: i64 = 1_000;
    for (chunks, 0..) |chunk, i| {
        at(&clock, first_write + @as(i64, @intCast(i)) * 200);
        try f.write("a.txt", chunk);
        try expect.equal(@as(usize, 0), (try f.watcher.poll(f.io, ms(0))).len);
        clock.advance(.fromMilliseconds(199));
        try expect.equal(@as(usize, 0), (try f.watcher.poll(f.io, ms(0))).len);
    }

    const last_write = first_write + @as(i64, chunks.len - 1) * 200;
    at(&clock, last_write + 399);
    try expect.equal(@as(usize, 0), (try f.watcher.poll(f.io, ms(0))).len);
    at(&clock, last_write + 400);
    const events = try f.watcher.poll(f.io, ms(0));
    try expect.equal(@as(usize, 1), events.len);
    try expect.equal(id, events[0].id);
    try expect.equal(Kind.modified, events[0].kind);
    try expect.equal(lookout.Target.file, events[0].target);
    try std.testing.expectEqualStrings(wanted, events[0].path);
    try expect.equal(@as(i96, first_write) * std.time.ns_per_ms, events[0].time.nanoseconds);

    // The deadline hands the change out once, including in later windows.
    try expect.equal(@as(usize, 0), (try f.watcher.poll(f.io, ms(0))).len);
    clock.advance(.fromMilliseconds(400));
    try expect.equal(@as(usize, 0), (try f.watcher.poll(f.io, ms(0))).len);
}

test "a watch on a single file reports writes to it" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("a.txt", "one");

        const target = try f.path("a.txt");
        defer std.testing.allocator.free(target);
        _ = try wait.add(&f.watcher, f.io, target, .{});
        try f.settle();

        try f.write("a.txt", "one and two");
        try f.expectEvent("a.txt", .modified);
    }
}

test "removing a directly watched file reports a file target" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("a.txt", "one");

        const target = try f.path("a.txt");
        defer std.testing.allocator.free(target);
        const id = try wait.add(&f.watcher, f.io, target, .{});
        try f.settle();
        try f.tmp.dir.deleteFile(std.testing.io, "a.txt");

        var found = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                if (event.id != id or event.kind != .removed or
                    !std.mem.eql(u8, event.path, target)) continue;
                try expect.equal(lookout.Target.file, event.target);
                found = true;
            }
        }
        try wait.seen(&f.watcher, found);
    }
}

test "a watch on a file that is already there does not call it new" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("a.txt", "one");

        const gpa = std.testing.allocator;
        const target = try f.path("a.txt");
        defer gpa.free(target);
        _ = try wait.add(&f.watcher, f.io, target, .{});

        // The same contract as for a directory, and the one a backend
        // that resolves accumulated flags against the file system has to
        // work for: the first thing that happens to a watched file is
        // what happened to it, not its creation.
        try f.write("a.txt", "one and two");
        var found = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                if (!std.mem.eql(u8, event.path, target)) continue;
                try std.testing.expect(event.kind != .created);
                found = true;
            }
        }
        try wait.seen(&f.watcher, found);
    }
}

test "a burst of writes on one path is one event" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("a.txt", "one");
        _ = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.settle();

        // Each write leaves a different size, so no backend can miss one
        // for want of clock resolution -- and yet one event is expected.
        try f.write("a.txt", "two.");
        try f.write("a.txt", "three..");
        try f.write("a.txt", "four....");

        const gpa = std.testing.allocator;
        const wanted = try f.path("a.txt");
        defer gpa.free(wanted);

        var seen: usize = 0;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(seen != 0)) {
            const events = try pace.poll(f.io, ms(200));
            for (events) |event| {
                if (std.mem.eql(u8, event.path, wanted)) seen += 1;
            }
        }
        try expect.equal(@as(usize, 1), seen);
    }
}

test "removing a watch stops its events" {
    const io = std.testing.io;
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        const id = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.write("a.txt", "one");
        try f.expectEvent("a.txt", .created);

        f.watcher.remove(io, id);
        try f.settle();

        try f.write("b.txt", "two");
        try f.expectQuiet();
    }
}

test "a recursive watch follows directories created after it" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });

        try f.tmp.dir.createDirPath(std.testing.io, "sub");
        try f.expectEvent("sub", .created);

        try f.write("sub/deep.txt", "one");
        try f.expectEvent("sub/deep.txt", .created);
    }
}

test "a directory that arrives with a tree in it reports the tree" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });
        try f.settle();

        // Built in one go, with no poll in between for the watcher to
        // register the directory before it has anything in it -- an
        // archive unpacked, a build writing a tree. Whatever is inside
        // when lookout first sees the directory is new, and a watcher
        // that took it for a baseline would report none of it and would
        // not watch the directories among it either.
        try f.tmp.dir.createDirPath(std.testing.io, "tree/deep");
        try f.write("tree/a.txt", "one");
        try f.write("tree/deep/b.txt", "two");

        try f.expectEvents(&.{
            .{ .sub_path = "tree", .kind = .created },
            .{ .sub_path = "tree/a.txt", .kind = .created },
            .{ .sub_path = "tree/deep", .kind = .created },
            .{ .sub_path = "tree/deep/b.txt", .kind = .created },
        });

        // And the deepest of them is watched, not merely listed once.
        try f.settle();
        try f.write("tree/deep/c.txt", "three");
        try f.expectEvent("tree/deep/c.txt", .created);
    }
}

test "a non-recursive watch ignores what happens below it" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "sub");
        _ = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.settle();

        try f.write("sub/deep.txt", "one");

        const gpa = std.testing.allocator;
        const wanted = try f.path("sub/deep.txt");
        defer gpa.free(wanted);
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.running()) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(!std.mem.eql(u8, event.path, wanted));
            }
        }
    }
}

test "an ignored subtree is watched by nobody" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "keep");
        try f.tmp.dir.createDirPath(std.testing.io, "skip/deeper");

        _ = try wait.add(&f.watcher, f.io, f.root, .{
            .recursive = true,
            .filter = .{ .ignore = &.{ "skip", "*.tmp" } },
        });
        try f.settle();

        const gpa = std.testing.allocator;
        const ignored = try f.path("skip");
        defer gpa.free(ignored);
        const scratch = try f.path("keep/notes.tmp");
        defer gpa.free(scratch);
        const wanted = try f.path("keep/notes.txt");
        defer gpa.free(wanted);

        try f.write("skip/a.txt", "one");
        try f.write("skip/deeper/b.txt", "two");
        try f.write("keep/notes.tmp", "three");
        try f.write("keep/notes.txt", "four");

        // Every poll until the wanted event arrives is also an assertion:
        // nothing from the ignored subtree, and nothing matching the
        // ignored glob, may appear in any of them.
        var found = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(!std.mem.startsWith(u8, event.path, ignored));
                try std.testing.expect(!std.mem.eql(u8, event.path, scratch));
                if (event.kind == .created and std.mem.eql(u8, event.path, wanted)) found = true;
            }
        }
        try wait.seen(&f.watcher, found);
    }
}

test "refilter changes a live watch's admitted paths and registrations" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        const io = std.testing.io;
        const gpa = std.testing.allocator;
        try f.tmp.dir.createDirPath(io, "old/deep");
        try f.tmp.dir.createDirPath(io, "new/deep");
        const id = try wait.add(&f.watcher, f.io, f.root, .{
            .recursive = true,
            .filter = .{ .ignore = &.{"new"} },
        });
        try f.settle();
        const before = f.watcher.stats().registrations;
        try f.watcher.refilter(f.io, id, .{ .ignore = &.{"old"} });
        try expect.equal(before, f.watcher.stats().registrations);
        const infos = try f.watcher.watches(gpa);
        defer gpa.free(infos);
        try expect.equal(@as(usize, 1), infos.len);
        try expect.equal(id, infos[0].id);
        try std.testing.expect(infos[0].recursive);

        const excluded = try f.path("old/deep/excluded.txt");
        defer gpa.free(excluded);
        const admitted = try f.path("new/deep/admitted.txt");
        defer gpa.free(admitted);
        try f.write("old/deep/excluded.txt", "x");
        try f.write("new/deep/admitted.txt", "x");
        var saw = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(saw)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(!std.mem.eql(u8, event.path, excluded));
                if (event.id == id and event.kind == .created and
                    std.mem.eql(u8, event.path, admitted)) saw = true;
            }
        }
        try std.testing.expect(saw);
        try expect.failure(error.UnknownWatch, f.watcher.refilter(f.io, .fromRaw(0xffffffff), .none));
    }
}

test "refilter reports writes to newly admitted files without recursion" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("admitted", "one");
        const id = try wait.add(&f.watcher, f.io, f.root, .{ .filter = .{ .ignore = &.{"admitted"} } });
        try f.settle();
        try f.watcher.refilter(f.io, id, .none);
        try f.overwrite("admitted", "two and three");
        try f.expectEvent("admitted", .modified);
    }
}

test "a file made while a filter left it out is known once another lets it in" {
    for (backends) |backend| {
        for ([_]lookout.Kind{ .removed, .modified }) |kind| {
            var f = try Fixture.init(backend);
            defer f.deinit();
            const id = try wait.add(&f.watcher, f.io, f.root, .{
                .recursive = true,
                .filter = .{ .ignore = &.{"admitted"} },
            });
            try f.settle();
            try f.write("admitted", "one");
            try f.settle();
            try f.watcher.refilter(f.io, id, .none);
            try f.settle();
            if (kind == .removed) {
                try f.tmp.dir.deleteFile(std.testing.io, "admitted");
            } else try f.overwrite("admitted", "two and three");
            try f.expectEvent("admitted", kind);
        }
    }
}

/// Makes a named pipe at `abs`, or skips where the system has none.
fn makePipe(abs: []const u8) !void {
    const name = try std.testing.allocator.dupeSentinel(u8, abs, 0);
    defer std.testing.allocator.free(name);
    const os = std.os.linux;
    switch (builtin.target.os.tag) {
        .windows => return error.SkipZigTest,
        .linux => try expect.equal(os.E.SUCCESS, os.errno(os.mknod(name, os.S.IFIFO | 0o600, 0))),
        else => {
            // libc's mkfifo, declared as the system documents it
            const c = struct {
                extern "c" fn mkfifo([*:0]const u8, std.c.mode_t) c_int;
            };
            try expect.equal(@as(c_int, 0), c.mkfifo(name, 0o600));
        },
    }
}

test "a named pipe nobody writes to holds up neither add nor poll" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        const pipe = try f.path("pipe");
        defer std.testing.allocator.free(pipe);
        try makePipe(pipe);
        try f.tmp.dir.symLink(std.testing.io, "pipe", "before", .{});
        _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true, .follow_symlinks = true });
        // The kernel queue may have nothing to say of a pipe. Its answer is
        // not the matter here, but that there is one.
        const own: ?lookout.WatchId = f.watcher.add(f.io, pipe, .{}) catch |err| refused: {
            try expect.equal(error.Unexpected, err);
            break :refused null;
        };
        if (own) |id| f.watcher.remove(f.io, id);
        try f.tmp.dir.symLink(std.testing.io, "pipe", "after", .{});
        try f.write("file", "x");
        try f.expectEvent("file", .created);
    }
}

/// Writes to one file without pause until told to stop.
const Busy = struct {
    dir: std.Io.Dir,
    name: []const u8,
    stop: std.atomic.Value(bool) = .init(false),
    refused: ?anyerror = null,

    fn run(w: *Busy) void {
        w.write() catch |err| {
            w.refused = err;
        };
    }

    fn write(w: *Busy) !void {
        const io = std.testing.io;
        const file = try w.dir.createFile(io, w.name, .{});
        defer file.close(io);
        while (!w.stop.load(.acquire)) try file.writePositionalAll(io, "xxxxxxxx", 0);
    }
};

test "poll ends at its timeout and at a wake while only what the filter leaves out changes" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("busy.log", "x");
        _ = try wait.add(&f.watcher, f.io, f.root, .{ .filter = .{ .ignore = &.{"*.log"} } });
        try f.settle();
        var writer: Busy = .{ .dir = f.tmp.dir, .name = "busy.log" };
        {
            const thread = try std.Thread.spawn(.{}, Busy.run, .{&writer});
            defer thread.join();
            defer writer.stop.store(true, .release);

            // Each returns, or the test does not end: how soon is not asked, on a
            // machine that may be busy.
            for (0..3) |_| {
                for (try f.watcher.poll(f.io, ms(50))) |event| try std.testing.expect(!std.mem.endsWith(u8, event.path, ".log"));
            }
            const Waker = struct {
                fn run(watcher: *Watcher) void {
                    std.testing.io.sleep(.fromMilliseconds(50), .awake) catch {};
                    watcher.wake();
                }
            };
            const waker = try std.Thread.spawn(.{}, Waker.run, .{&f.watcher});
            defer waker.join();
            _ = try f.watcher.poll(f.io, .none);
        }
        if (writer.refused) |err| return err;
    }
}

test "another name of a watched file taken away leaves the file watched" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    for (backends) |backend| {
        // The file itself watched, and the directory it is in.
        for ([_]bool{ false, true }) |direct| {
            var f = try Fixture.init(backend);
            defer f.deinit();
            var other = std.testing.tmpDir(.{});
            defer other.cleanup();
            try f.write("a", "one");
            try f.tmp.dir.hardLink("a", other.dir, "b", std.testing.io, .{});
            const a = try f.path("a");
            defer std.testing.allocator.free(a);
            _ = try wait.add(&f.watcher, f.io, if (direct) a else f.root, .{});
            try f.settle();
            try other.dir.rename("b", other.dir, "c", std.testing.io);
            try other.dir.deleteFile(std.testing.io, "c");
            var ledger: Ledger = .{};
            defer ledger.deinit();
            try ledger.drain(&f);
            ledger.without(&f, &.{ .removed, .renamed }) catch |err| {
                std.debug.print("the watch was on {s}\n", .{if (direct) "the file" else "its directory"});
                return err;
            };
            try f.overwrite("a", "one and two");
            try f.expectEvent("a", .modified);
        }
    }
}

test "a write to a file the filter leaves out is not reported, though the file came after the watch" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{ .filter = .{ .only = &.{"*.toml"} } });
        try f.write("notes.txt", "one");
        try f.settle();
        const registrations = f.watcher.stats().registrations;
        try f.overwrite("notes.txt", "two and three");
        try f.write("a.toml", "x");
        const left_out = try f.path("notes.txt");
        defer std.testing.allocator.free(left_out);
        const wanted = try f.path("a.toml");
        defer std.testing.allocator.free(wanted);
        var saw = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.past(saw)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(!std.mem.eql(u8, event.path, left_out));
                if (std.mem.eql(u8, event.path, wanted)) saw = true;
            }
        }
        try wait.seen(&f.watcher, saw);
        // `kqueue` holds one more for the file it reports.
        try expect.equal(registrations + @intFromBool(backend == .kqueue), f.watcher.stats().registrations);
    }
}

test "refilter seeds the entry budget of newly admitted directories" {
    for (backends) |backend| {
        var f = try Fixture.initOptions(.{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .max_dir_entries = 2,
        });
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "new");
        try f.write("new/a", "x");
        try f.write("new/b", "x");
        const id = try wait.add(&f.watcher, f.io, f.root, .{
            .recursive = true,
            .filter = .{ .ignore = &.{"new"} },
        });
        try f.settle();
        try f.watcher.refilter(f.io, id, .none);
        try f.write("new/c", "x");
        var overflowed = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(overflowed)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                if (event.id == id and event.kind == .overflow and
                    std.mem.eql(u8, event.path, f.root)) overflowed = true;
            }
        }
        try wait.seen(&f.watcher, overflowed);
    }
}

test "refilter does not count a queued creation twice" {
    for (backends) |backend| {
        var f = try Fixture.initOptions(.{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .max_dir_entries = 2,
        });
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "keep");
        const id = try wait.add(&f.watcher, f.io, f.root, .{
            .recursive = true,
            .filter = .{ .ignore = &.{"*.tmp"} },
        });
        try f.settle();
        try f.write("keep/seed.txt", "x");
        try f.expectEvent("keep/seed.txt", .created);
        try f.settle();
        // This creation may already be queued by the kernel when the
        // filter changes. Reading its directory into the budget and then
        // counting the queued creation again would invent an overflow.
        try f.write("keep/live.tmp", "x");
        try f.watcher.refilter(f.io, id, .none);
        try f.write("keep/live.tmp", "xx");
        const subject = try f.path("keep/live.tmp");
        defer std.testing.allocator.free(subject);
        var saw = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(saw)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(event.id != id or event.kind != .overflow);
                if (event.id == id and std.mem.eql(u8, event.path, subject) and
                    (event.kind == .created or event.kind == .modified)) saw = true;
            }
        }
        try wait.seen(&f.watcher, saw);
    }
}

test "writes after refilter are reported while a writer runs through the change" {
    const Writer = struct {
        phase: std.atomic.Value(bool) = .init(false),
        progress: std.atomic.Value(u32) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),

        const Self = @This();

        fn run(self: *Self, dir: std.Io.Dir) void {
            var i: u32 = 0;
            while (!self.phase.load(.acquire)) : (i += 1) {
                dir.writeFile(std.testing.io, .{ .sub_path = "keep/live.txt", .data = "x" }) catch {
                    self.failed.store(true, .release);
                    return;
                };
                dir.writeFile(std.testing.io, .{ .sub_path = "new/live.txt", .data = "x" }) catch {
                    self.failed.store(true, .release);
                    return;
                };
                self.progress.store(i + 1, .release);
                nap(1);
            }
            for (0..4) |j| {
                var keep_buf: [40]u8 = undefined;
                var new_buf: [40]u8 = undefined;
                var skip_buf: [40]u8 = undefined;
                const keep = std.mem.print(&keep_buf, "keep/post-{d}.txt", .{j}) catch unreachable;
                const new = std.mem.print(&new_buf, "new/post-{d}.txt", .{j}) catch unreachable;
                const skip = std.mem.print(&skip_buf, "skip/post-{d}.txt", .{j}) catch unreachable;
                dir.writeFile(std.testing.io, .{ .sub_path = keep, .data = "x" }) catch {
                    self.failed.store(true, .release);
                    return;
                };
                dir.writeFile(std.testing.io, .{ .sub_path = new, .data = "x" }) catch {
                    self.failed.store(true, .release);
                    return;
                };
                dir.writeFile(std.testing.io, .{ .sub_path = skip, .data = "x" }) catch {
                    self.failed.store(true, .release);
                    return;
                };
            }
        }
    };

    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        const io = std.testing.io;
        const gpa = std.testing.allocator;
        try f.tmp.dir.createDirPath(io, "keep");
        try f.tmp.dir.createDirPath(io, "new");
        try f.tmp.dir.createDirPath(io, "skip");
        const id = try wait.add(&f.watcher, f.io, f.root, .{
            .recursive = true,
            .filter = .{ .ignore = &.{ "new", "skip" } },
        });
        try f.settle();

        var writer: Writer = .{};
        {
            const thread = try std.Thread.spawn(.{}, Writer.run, .{ &writer, f.tmp.dir });
            errdefer {
                writer.phase.store(true, .release);
                thread.join();
            }
            const began: std.Io.Timestamp = .now(io, .awake);
            while (writer.progress.load(.acquire) == 0 and !writer.failed.load(.acquire)) {
                if (began.durationTo(.now(io, .awake)).toMilliseconds() > (wait.Bounds{}).wait) return error.WriterNeverWrote;
                try io.sleep(.fromMilliseconds(1), .awake);
            }
            try std.testing.expect(!writer.failed.load(.acquire));
            try f.watcher.refilter(f.io, id, .{ .ignore = &.{"skip"} });
            writer.phase.store(true, .release);
            thread.join();
        }
        try std.testing.expect(!writer.failed.load(.acquire));

        var wanted: [8][]u8 = undefined;
        for (0..4) |j| {
            var keep_buf: [40]u8 = undefined;
            var new_buf: [40]u8 = undefined;
            wanted[2 * j] = try f.path(try std.mem.print(&keep_buf, "keep/post-{d}.txt", .{j}));
            wanted[2 * j + 1] = try f.path(try std.mem.print(&new_buf, "new/post-{d}.txt", .{j}));
        }
        defer for (wanted) |path| gpa.free(path);
        const excluded = try f.path("skip");
        defer gpa.free(excluded);
        var seen: [8]bool = @splat(false);
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(std.mem.allEqual(bool, &seen, true))) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(!lookout.path.within(excluded, event.path));
                if (event.id != id or event.kind != .created) continue;
                for (wanted, &seen) |path, *hit| {
                    if (std.mem.eql(u8, path, event.path)) hit.* = true;
                }
            }
        }
        if (!std.mem.allEqual(bool, &seen, true)) return wait.missed(&f.watcher);
        try std.testing.expect(std.mem.allEqual(bool, &seen, true));
    }
}

/// State belongs in the failure output even when error traces are disabled.
fn dumpDelivery(f: *const Fixture, phase: []const u8) void {
    std.debug.print("refilter backend={s} phase={s} root={s} stats={any}\n", .{
        @tagName(f.watcher.backend()), phase, f.root, f.watcher.stats(),
    });
    for (f.watcher.batch.events.items) |event| {
        std.debug.print("event id={d} kind={s} path={s} from={?s}\n", .{
            event.id.raw(), @tagName(event.kind), event.path, event.from,
        });
    }
    for (f.watcher.batch.held.keys(), f.watcher.batch.held.values()) |key, held| {
        std.debug.print("held id={d} kind={s} path={s} from={?s} last_ns={d} size={?d}\n", .{
            key.id.raw(), @tagName(held.kind), key.path, held.from, held.last.raw(), held.size,
        });
    }
}

test "refilter drops held events that the new filter excludes" {
    const io = std.testing.io;
    for (backends) |backend| {
        var f = try Fixture.initOptions(.{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .debounce = .fromMilliseconds(200),
        });
        defer f.deinit();
        var phase: []const u8 = "setup";
        errdefer dumpDelivery(&f, phase);
        try f.tmp.dir.createDirPath(std.testing.io, "old");
        try f.tmp.dir.createDirPath(std.testing.io, "new");
        try f.write("old/held.txt", "before");
        try f.write("new/after.txt", "before");
        const id = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });
        try f.settle();
        const old = try f.path("old/held.txt");
        defer std.testing.allocator.free(old);
        const excluded = try f.path("old");
        defer std.testing.allocator.free(excluded);
        const new = try f.path("new/after.txt");
        defer std.testing.allocator.free(new);
        try f.overwrite("old/held.txt", "after!");
        // Stage the state refilter owns. Observing a kernel event inside a
        // live 200 ms window races a descheduled test thread against promote.
        // An already due hold must also be discarded before the next poll.
        phase = "stage old hold";
        try f.watcher.batch.push(std.testing.allocator, io, id, old, .modified, .file);
        const held = f.watcher.batch.held.getPtr(.{ .id = id, .path = old }).?;
        held.last = held.last.saturatingSub(.fromRaw(201 * std.time.ns_per_ms));
        phase = "refilter";
        try f.watcher.refilter(f.io, id, .{ .ignore = &.{"old"} });
        for (f.watcher.batch.held.keys()) |key|
            try std.testing.expect(key.id != id or !lookout.path.within(excluded, key.path));
        phase = "observe admitted write";
        try f.overwrite("new/after.txt", "after!");
        var saw = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(saw)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(!std.mem.eql(u8, event.path, old));
                if (event.id == id and event.kind == .modified and
                    std.mem.eql(u8, event.path, new)) saw = true;
            }
        }
        try wait.seen(&f.watcher, saw);
    }
}

test "a folder appearing under a newly admitted path during refilter is reached" {
    const Gate = struct {
        go: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),

        const Self = @This();

        /// The predicate, asking through the gate it holds.
        const Asking = struct {
            allowing: lookout.Filter.Allow = .{ .allowFn = allow },
            gate: *Self,
        };

        fn allow(a: *const lookout.Filter.Allow, subject: []const u8) bool {
            const gate = @as(*const Asking, @alignCast(@fieldParentPtr("allowing", a))).gate;
            if (std.mem.eql(u8, std.Io.Dir.path.basename(subject), "new") and
                !gate.go.swap(true, .acq_rel))
            {
                while (!gate.done.load(.acquire))
                    nap(1);
            }
            return true;
        }

        fn create(gate: *Self, dir: std.Io.Dir) void {
            while (!gate.go.load(.acquire))
                nap(1);
            dir.createDirPath(std.testing.io, "new/racing") catch {
                gate.failed.store(true, .release);
                gate.done.store(true, .release);
                return;
            };
            dir.writeFile(std.testing.io, .{ .sub_path = "new/racing/inside.txt", .data = "x" }) catch {
                gate.failed.store(true, .release);
            };
            gate.done.store(true, .release);
        }
    };

    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "new");
        const id = try wait.add(&f.watcher, f.io, f.root, .{
            .recursive = true,
            .filter = .{ .ignore = &.{"new"} },
        });
        const before = f.watcher.stats().registrations;
        var gate: Gate = .{};
        {
            const thread = try std.Thread.spawn(.{}, Gate.create, .{ &gate, f.tmp.dir });
            errdefer {
                gate.go.store(true, .release);
                thread.join();
            }
            if (backend == .windows) {
                // This backend's kernel already traverses all directories;
                // refilter does not invoke the caller's predicate itself.
                gate.go.store(true, .release);
            }
            const asking: Gate.Asking = .{ .gate = &gate };
            try f.watcher.refilter(f.io, id, .{ .allow = &asking.allowing });
            gate.go.store(true, .release);
            thread.join();
        }
        try std.testing.expect(!gate.failed.load(.acquire));
        if (lookout.prunesIgnored(backend))
            try std.testing.expect(f.watcher.stats().registrations >= before + 2);
        try f.write("new/racing/after.txt", "x");
        try f.expectEvent("new/racing/after.txt", .created);
    }
}

/// Excludes anything whose name starts with a dot, which is the kind of
/// rule a pattern list cannot state and a caller can.
const not_hidden: lookout.Filter.Allow = .{ .allowFn = notHidden };

fn notHidden(_: *const lookout.Filter.Allow, path: []const u8) bool {
    return !std.mem.startsWith(u8, std.Io.Dir.path.basename(path), ".");
}

test "a caller predicate excludes what a pattern cannot say" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, ".hidden");

        _ = try wait.add(&f.watcher, f.io, f.root, .{
            .recursive = true,
            .filter = .{ .allow = &not_hidden },
        });
        try f.settle();

        const gpa = std.testing.allocator;
        const hidden = try f.path(".hidden");
        defer gpa.free(hidden);
        const wanted = try f.path("visible.txt");
        defer gpa.free(wanted);

        try f.write(".hidden/a.txt", "one");
        try f.write("visible.txt", "two");

        var found = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(!std.mem.startsWith(u8, event.path, hidden));
                if (event.kind == .created and std.mem.eql(u8, event.path, wanted)) found = true;
            }
        }
        try wait.seen(&f.watcher, found);
    }
}

test "an ignored subtree costs nothing where lookout does the recursion" {
    for (backends) |backend| {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        try tmp.dir.createDirPath(io, "keep");
        try tmp.dir.createDirPath(io, "skip/one");
        try tmp.dir.createDirPath(io, "skip/two");

        var plain: Watcher = try .init(gpa, std.testing.io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer plain.deinit(io);
        _ = try wait.add(&plain, io, root, .{ .recursive = true });

        var filtered: Watcher = try .init(gpa, std.testing.io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer filtered.deinit(io);
        _ = try wait.add(&filtered, io, root, .{
            .recursive = true,
            .filter = .{ .ignore = &.{"skip"} },
        });

        // The claim in README.md, asserted rather than described: where
        // lookout recurses, an excluded directory is never registered;
        // where the kernel recurses, it was never told and the filter
        // can only drop the events.
        if (lookout.prunesIgnored(backend)) {
            try std.testing.expect(filtered.stats().registrations < plain.stats().registrations);
        } else {
            try expect.equal(
                plain.stats().registrations,
                filtered.stats().registrations,
            );
        }
    }
}

test "a tree the filter ignores gets no registration however it grows" {
    // A caller that backs `allow` with a repository's ignore rules, and
    // one that names the usual build trees by glob, both expect those
    // trees to cost nothing where lookout does the recursion -- not to be
    // watched and then filtered.
    const Rules = struct {
        /// What a repository's ignore file might say: two names, at any
        /// depth. Asked about every path under the watch, directories
        /// included.
        allowing: lookout.Filter.Allow = .{ .allowFn = allow },
        asked: *usize,

        fn allow(a: *const lookout.Filter.Allow, path: []const u8) bool {
            const asked = @as(*const @This(), @alignCast(@fieldParentPtr("allowing", a))).asked;
            asked.* += 1;
            const name = std.Io.Dir.path.basename(path);
            return !std.mem.eql(u8, name, "build") and !std.mem.eql(u8, name, "generated");
        }
    };
    for (backends) |backend| {
        if (!lookout.prunesIgnored(backend)) continue;
        var f = try Fixture.init(backend);
        defer f.deinit();
        const gpa = std.testing.allocator;
        const io = std.testing.io;

        try f.tmp.dir.createDirPath(io, "src");
        try f.tmp.dir.createDirPath(io, "node_modules/left-pad");
        try f.tmp.dir.createDirPath(io, "zig-out/bin");
        try f.tmp.dir.createDirPath(io, "build/obj");
        try f.write("src/wanted.txt", "one");

        var asked: usize = 0;
        const asking: Rules = .{ .asked = &asked };
        _ = try wait.add(&f.watcher, f.io, f.root, .{
            .recursive = true,
            .filter = .{
                .ignore = &.{ "node_modules", "zig-*" },
                .allow = &asking.allowing,
            },
        });
        try f.settle();
        // The root and `src`, and nothing in or below the three ignored
        // trees -- plus, on `kqueue`, the one file it holds open to see
        // it written.
        const before = f.watcher.stats().registrations;
        try expect.equal(@as(usize, if (backend == .kqueue) 3 else 2), before);
        try std.testing.expect(asked > 0);

        // The ignored trees grow, deep, and new ones appear beside them,
        // named by the glob and by the rule.
        try f.tmp.dir.createDirPath(io, "node_modules/left-pad/lib/deep/deeper");
        try f.write("node_modules/left-pad/lib/deep/index.js", "x");
        try f.tmp.dir.createDirPath(io, "zig-out/bin/more");
        try f.write("zig-out/bin/more/app", "x");
        try f.tmp.dir.createDirPath(io, "zig-cache/o/1234");
        try f.write("zig-cache/o/1234/obj", "x");
        try f.tmp.dir.createDirPath(io, "build/obj/deep");
        try f.write("build/obj/deep/a.o", "x");
        try f.tmp.dir.createDirPath(io, "src/generated/deep");
        try f.write("src/generated/deep/out.zig", "x");

        // A wanted file beside them is still reported, and by then
        // everything that happened before it has been seen.
        try f.write("src/wanted.txt", "one and two");

        const ignored = [_][]const u8{ "node_modules", "zig-out", "zig-cache", "build", "src/generated" };
        var roots: [ignored.len][]u8 = undefined;
        for (ignored, &roots) |sub, *slot| slot.* = try f.path(sub);
        defer for (roots) |r| gpa.free(r);
        const wanted = try f.path("src/wanted.txt");
        defer gpa.free(wanted);

        var found = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                for (roots) |r| try std.testing.expect(!std.mem.startsWith(u8, event.path, r));
                if (event.kind == .modified and std.mem.eql(u8, event.path, wanted)) found = true;
            }
        }
        try wait.seen(&f.watcher, found);
        for (try pace.poll(f.io, ms(200))) |event| {
            for (roots) |r| try std.testing.expect(!std.mem.startsWith(u8, event.path, r));
        }
        try expect.equal(before, f.watcher.stats().registrations);
    }
}

test "a directory past the entry limit reports overflow against the watch root" {
    for (backends) |backend| {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        var watcher: Watcher = try .init(gpa, std.testing.io, .{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .max_dir_entries = 2,
        });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{});

        for (0..6) |i| {
            var name: [8]u8 = undefined;
            try tmp.dir.writeFile(io, .{
                .sub_path = std.mem.print(&name, "f{d}", .{i}) catch unreachable,
                .data = "x",
            });
        }

        var found = false;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(io, ms(200))) |event| {
                if (event.kind == .overflow and std.mem.eql(u8, event.path, root)) found = true;
            }
        }
        try wait.seen(&watcher, found);
    }
}

test "a directory past the entry limit when it is watched says so, or says every write in it" {
    // `kqueue` hears of a write only from a file it holds, and holds none
    // past the limit. Nothing has the directory listed again for it.
    for (backends) |backend| {
        for ([_]bool{ false, true }) |later| {
            var f = try Fixture.initOptions(.{
                .backend = backend,
                .poll_interval = .fromMilliseconds(20),
                .max_dir_entries = 2,
            });
            defer f.deinit();
            const make = struct {
                fn full(on: *Fixture) !void {
                    try on.tmp.dir.createDirPath(std.testing.io, "full");
                    for (0..6) |i| {
                        var name: [16]u8 = undefined;
                        try on.write(try std.mem.print(&name, "full/f{d}", .{i}), "one");
                    }
                }
            }.full;
            // There at `add`, or made below a watch that recurses.
            if (!later) try make(&f);
            _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });
            if (later) try make(&f);
            var ledger: Ledger = .{};
            defer ledger.deinit();
            // A polled directory past the limit says so at every scan, and is
            // never quiet.
            if (backend != .poll) try ledger.drain(&f);
            for (0..6) |i| {
                var name: [16]u8 = undefined;
                try f.overwrite(try std.mem.print(&name, "full/f{d}", .{i}), "one and two");
            }
            var told = false;
            var pace: wait.Pace = try .start(&f.watcher);
            defer pace.end();
            while (true) {
                told = true;
                for (0..6) |i| {
                    var name: [16]u8 = undefined;
                    var reported = false;
                    const subject = try f.path(try std.mem.print(&name, "full/f{d}", .{i}));
                    defer std.testing.allocator.free(subject);
                    for (ledger.seen.items) |key| {
                        if (key.kind == .overflow) reported = true;
                        if (key.kind == .modified and std.mem.eql(u8, key.path, subject)) reported = true;
                    }
                    if (!reported) told = false;
                }
                if (!try pace.until(told)) break;
                try ledger.note(try pace.poll(f.io, ms(200)));
            }
            try wait.seen(&f.watcher, told);
        }
    }
}

test "a directory past the entry limit says so once where the system names every entry, and once as it comes back" {
    for (backends) |backend| {
        // These list the directory, and miss names past the limit each time.
        if (backend == .kqueue or backend == .poll) continue;
        var f = try Fixture.initOptions(.{ .backend = backend, .max_dir_entries = 2 });
        defer f.deinit();
        const id = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });
        try f.settle();
        var ledger: Ledger = .{};
        defer ledger.deinit();
        for ([_][]const u8{ "a", "b", "c" }) |name| try f.write(name, "one");
        try ledger.await(&f, &.{.{ .id = id, .sub_path = "", .kind = .overflow }});
        try ledger.drain(&f);
        const past = ledger.count(id, .overflow, f.root);

        // Told as any change is.
        const one = try f.path("a");
        defer std.testing.allocator.free(one);
        for ([_][]const u8{ "one and two", "one and two and three" }, 1..) |text, writes| {
            try f.overwrite("a", text);
            var pace: wait.Pace = try .start(&f.watcher);
            defer pace.end();
            while (try pace.until(ledger.count(id, .modified, one) >= writes)) try ledger.note(try pace.poll(f.io, ms(200)));
            try ledger.drain(&f);
        }
        try expect.equal(past, ledger.count(id, .overflow, f.root));

        try f.tmp.dir.deleteFile(std.testing.io, "c");
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(ledger.count(id, .overflow, f.root) > past)) try ledger.note(try pace.poll(f.io, ms(200)));
        try wait.seen(&f.watcher, ledger.count(id, .overflow, f.root) > past);
        try f.tmp.dir.deleteFile(std.testing.io, "b");
        try ledger.drain(&f);
        try expect.equal(past + 1, ledger.count(id, .overflow, f.root));
    }
}

test "an overflow is returned before the debounce window closes" {
    var f = try Fixture.initOptions(.{
        .backend = .poll,
        .poll_interval = .fromMilliseconds(20),
        .debounce = .fromMilliseconds(300),
        .max_dir_entries = 2,
    });
    defer f.deinit();
    const id = try wait.add(&f.watcher, f.io, f.root, .{});
    for (0..3) |i| {
        var name: [8]u8 = undefined;
        try f.write(try std.mem.print(&name, "f{d}", .{i}), "x");
    }
    // A non-blocking poll must return the scan's actual loss notice,
    // even though no ordinary change has had time to go quiet.
    const events = try f.watcher.poll(f.io, ms(0));
    try expect.equal(@as(usize, 1), events.len);
    try expect.equal(Kind.overflow, events[0].kind);
    try expect.equal(id, events[0].id);
    try std.testing.expectEqualStrings(f.root, events[0].path);
}

test "what an overflow lost can be read back from a baseline" {
    for (backends) |backend| {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        // A budget of two entries, so the sixth file is certain to put
        // the watch past it and the watcher is certain to say so.
        var watcher: Watcher = try .init(gpa, std.testing.io, .{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .max_dir_entries = 2,
        });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{});

        // Seeded where the watch is taken, which is the only moment the
        // two can be made to agree.
        var base: lookout.Baseline = try .seed(gpa, io, root, .{});
        defer base.deinit();

        for (0..6) |i| {
            var name: [8]u8 = undefined;
            try tmp.dir.writeFile(io, .{
                .sub_path = std.mem.print(&name, "f{d}", .{i}) catch unreachable,
                .data = "x",
            });
        }

        var overflowed = false;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(overflowed)) {
            for (try pace.poll(io, ms(200))) |event| {
                if (event.kind == .overflow and std.mem.eql(u8, event.path, root)) overflowed = true;
            }
        }
        try wait.seen(&watcher, overflowed);

        // The watcher said its record was incomplete and could not say
        // what was missing. The baseline can: all six, by name.
        var created: usize = 0;
        for (try base.diff(io)) |change| {
            if (change.kind == .created) created += 1;
        }
        try expect.equal(@as(usize, 6), created);
    }
}

test "a finished write is reported where the backend is told about it" {
    for (backends) |backend| {
        var f = try Fixture.initOptions(.{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .kinds = .{ .closed = true },
        });
        defer f.deinit();
        try f.write("a.txt", "one");
        _ = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.settle();

        const gpa = std.testing.allocator;
        const wanted = try f.path("a.txt");
        defer gpa.free(wanted);

        // Writing a file opens it, writes it and closes it, which is the
        // whole of what a backend that is told about closes can see.
        try f.write("a.txt", "one and two");

        var closed = false;
        var otherwise = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(closed or otherwise)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                if (!std.mem.eql(u8, event.path, wanted)) continue;
                if (event.kind == .closed) closed = true else otherwise = true;
            }
        }
        if (!(closed or otherwise)) return wait.missed(&f.watcher);

        // `lookout.reportsCloses` is asserted rather than accepted either
        // way, so a kind that is one backend's truth cannot come to mean
        // nothing in particular on the others: where it is false the
        // write arrives as a write and no `closed` ever comes.
        if (lookout.reportsCloses(backend)) {
            try std.testing.expect(closed);
        } else {
            try std.testing.expect(otherwise);
            try std.testing.expect(!closed);
        }
    }
}

test "closes are not reported unless they are asked for" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("a.txt", "one");
        _ = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.settle();

        const gpa = std.testing.allocator;
        const wanted = try f.path("a.txt");
        defer gpa.free(wanted);

        try f.write("a.txt", "one and two");

        // The default is the same contract on every backend: a write is
        // `modified`, and the backend that could say more is not asked.
        var found = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(event.kind != .closed);
                if (event.kind == .modified and std.mem.eql(u8, event.path, wanted)) found = true;
            }
        }
        try wait.seen(&f.watcher, found);
    }
}

/// Writes `count` files with names long enough that the change records
/// the Windows kernel keeps for them are worth measuring: each is twelve
/// bytes and the name in UTF-16.
fn writeBurst(dir: std.Io.Dir, count: usize) !void {
    for (0..count) |i| {
        var name: [96]u8 = undefined;
        const sub_path = std.mem.print(
            &name,
            "a-rather-long-name-so-that-one-record-is-not-small-{d}.txt",
            .{i},
        ) catch unreachable;
        try dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = "x" });
    }
}

test "the Windows read buffer is the size the caller asked for" {
    // `ReadDirectoryChangesW` is the only backend with a buffer of this
    // kind, and the claim is about what the kernel does with it.
    if (!lookout.supported(.windows)) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const burst = 300;

    // At the floor. Nothing polls while the burst is written, so the
    // kernel has to hold all of it in the buffer it was given, and four
    // kilobytes is a tenth of what it needs.
    {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        var watcher: Watcher = try .init(gpa, std.testing.io, .{
            .backend = .windows,
            .buffer_bytes = .fromRaw(4 * 1024),
        });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{});
        try writeBurst(tmp.dir, burst);

        var overflowed = false;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(overflowed)) {
            for (try pace.poll(io, ms(200))) |event| {
                if (event.kind == .overflow and std.mem.eql(u8, event.path, root)) overflowed = true;
            }
        }
        try wait.seen(&watcher, overflowed);
    }

    // A megabyte, the same burst. Room for all of it, so the caller is
    // told what changed instead of being told to look again.
    {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        var watcher: Watcher = try .init(gpa, std.testing.io, .{
            .backend = .windows,
            .buffer_bytes = .fromRaw(1024 * 1024),
        });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{});
        try writeBurst(tmp.dir, burst);

        var created: usize = 0;
        var overflowed = false;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.past(created > 0)) {
            for (try pace.poll(io, ms(200))) |event| {
                if (event.kind == .overflow and std.mem.eql(u8, event.path, root)) overflowed = true;
                if (event.kind == .created) created += 1;
            }
        }
        try std.testing.expect(!overflowed);
        try std.testing.expect(created > 0);
    }
}

test "the descriptor is present exactly when the backend has one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var polling: Watcher = try .init(gpa, std.testing.io, .{ .backend = .poll });
    defer polling.deinit(io);
    try expect.equal(lookout.Backend.poll, polling.backend());
    try expect.equal(@as(?std.posix.fd_t, null), polling.fd());

    for (backends) |backend| {
        if (backend == .poll) continue;
        var kernel: Watcher = try .init(gpa, std.testing.io, .{ .backend = backend });
        defer kernel.deinit(io);
        try expect.equal(backend, kernel.backend());
        // A read on Windows ends in an event, which is no descriptor.
        try expect.equal(backend != .windows, kernel.fd() != null);
    }
}

test "a backend this target was not built with is refused, not a compile error" {
    const gpa = std.testing.allocator;
    const absent: lookout.Backend = if (lookout.supported(.inotify)) .kqueue else .inotify;
    try std.testing.expect(!lookout.supported(absent));
    try expect.failure(
        error.BackendUnavailable,
        Watcher.init(gpa, std.testing.io, .{ .backend = absent }),
    );
}

test "one watcher watches a path once" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{});
        try expect.failure(
            error.PathAlreadyWatched,
            wait.add(&f.watcher, f.io, f.root, .{}),
        );
    }
}

test "overlapping watches report the same path under both ids" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "child");

        const gpa = std.testing.allocator;
        const child = try f.path("child");
        defer gpa.free(child);
        const changed = try f.path("child/file.txt");
        defer gpa.free(changed);

        const parent_id = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });
        const child_id = try wait.add(&f.watcher, f.io, child, .{});
        try f.settle();
        try f.write("child/file.txt", "one");

        var parent_seen = false;
        var child_seen = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(parent_seen and child_seen)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                if (event.kind != .created or !std.mem.eql(u8, event.path, changed)) continue;
                if (event.id == parent_id) parent_seen = true;
                if (event.id == child_id) child_seen = true;
            }
        }
        if (!(parent_seen and child_seen)) return wait.missed(&f.watcher);
        if (!parent_seen or !child_seen) {
            std.debug.print("{s}: parent={any}, child={any}\n", .{
                @tagName(backend), parent_seen, child_seen,
            });
        }
        try std.testing.expect(parent_seen);
        try std.testing.expect(child_seen);
    }
}

test "removing a watch discards events held for a quiet window" {
    const io = std.testing.io;
    for (backends) |backend| {
        var f = try Fixture.initOptions(.{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .debounce = .fromMilliseconds(300),
        });
        defer f.deinit();
        try f.write("a.txt", "one");
        const id = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.settle();

        try f.write("a.txt", "two");
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(f.watcher.stats().held != 0)) {
            _ = try pace.poll(f.io, ms(0));
            if (f.watcher.stats().held == 0) {
                try std.testing.io.sleep(.fromMilliseconds(20), .awake);
            }
        }
        if (f.watcher.stats().held == 0) return wait.missed(&f.watcher);
        try expect.equal(@as(usize, 1), f.watcher.stats().held);

        f.watcher.remove(io, id);
        try expect.equal(@as(usize, 0), f.watcher.stats().held);
        try f.expectQuiet();
    }
}

test "a zero timeout is one check, not a refusal to look" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{});
        // Nothing has happened, so a zero timeout must come straight back
        // empty rather than block.
        try expect.equal(@as(usize, 0), (try f.watcher.poll(f.io, ms(0))).len);

        try f.write("a.txt", "one");

        // And it must still ask the kernel. A zero timeout that returned
        // before making the call reported nothing, ever, which no amount
        // of retrying would have fixed.
        const gpa = std.testing.allocator;
        const wanted = try f.path("a.txt");
        defer gpa.free(wanted);

        var found = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(f.io, ms(0))) |event| {
                if (event.kind == .created and std.mem.eql(u8, event.path, wanted)) found = true;
            }
        }
        try wait.seen(&f.watcher, found);
    }
}

test "a path that does not exist yet can be watched" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();

        const gpa = std.testing.allocator;
        const target = try f.path("later/inside");
        defer gpa.free(target);

        // Two levels missing, and the options are the real watch's: they
        // are held until there is something to apply them to.
        const id = try wait.add(&f.watcher, f.io, target, .{
            .pending = true,
            .recursive = true,
            .filter = .{ .ignore = &.{"skip"} },
        });
        try expect.equal(@as(usize, 0), (try f.watcher.poll(f.io, ms(200))).len);

        // The tree appears one level at a time; the watch steps down with
        // it and reports the path it was asked about, not the steps.
        try f.tmp.dir.createDirPath(std.testing.io, "later");
        try f.tmp.dir.createDirPath(std.testing.io, "later/inside");
        try f.expectEvent("later/inside", .created);
        for (f.watcher.batch.events.items) |event| {
            if (std.mem.eql(u8, event.path, target)) {
                try expect.equal(id, event.id);
            }
        }

        // The promoted watch is the one watch the watcher holds. A
        // backend that took the parked watch's cancelled registration for
        // the new one's would have closed it again here.
        try expect.equal(@as(usize, 1), f.watcher.stats().watches);
        try std.testing.expect(f.watcher.stats().registrations >= 1);
        try f.settle();

        // And it is the real watch now, recursion and filter included.
        try f.tmp.dir.createDirPath(std.testing.io, "later/inside/sub");
        try f.tmp.dir.createDirPath(std.testing.io, "later/inside/skip");
        try f.write("later/inside/skip/hidden.txt", "one");
        try f.write("later/inside/sub/deep.txt", "two");

        const ignored = try f.path("later/inside/skip");
        defer gpa.free(ignored);
        const wanted = try f.path("later/inside/sub/deep.txt");
        defer gpa.free(wanted);

        var found = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(!std.mem.startsWith(u8, event.path, ignored));
                if (event.kind == .created and std.mem.eql(u8, event.path, wanted)) found = true;
            }
        }
        try wait.seen(&f.watcher, found);
    }
}

test "what is made in a pending path as it appears is reported by the watch it becomes" {
    // The folder and what goes into it are made before the watcher reads
    // a thing: the watch is promoted after the entries are already there,
    // and they are reported as created against it rather than lost in
    // the gap between the parked watch and the real one.
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        const gpa = std.testing.allocator;
        const target = try f.path("later");
        defer gpa.free(target);

        const id = try wait.add(&f.watcher, f.io, target, .{ .pending = true, .recursive = true });
        try expect.equal(@as(usize, 0), (try f.watcher.poll(f.io, ms(200))).len);

        try f.tmp.dir.createDirPath(std.testing.io, "later/sub");
        try f.write("later/a.txt", "one");
        try f.write("later/sub/b.txt", "two");

        var ledger: Ledger = .{};
        defer ledger.deinit();
        try ledger.await(&f, &.{
            .{ .id = id, .sub_path = "later", .kind = .created },
            .{ .id = id, .sub_path = "later/a.txt", .kind = .created },
            .{ .id = id, .sub_path = "later/sub/b.txt", .kind = .created },
        });

        // each once, whether the backend saw it as well or not
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.running()) {
            const events = try pace.poll(f.io, ms(200));
            try ledger.note(events);
        }
        for ([_][]const u8{ "later/a.txt", "later/sub/b.txt" }) |sub_path| {
            const p = try f.path(sub_path);
            defer gpa.free(p);
            try expect.equal(@as(usize, 1), ledger.count(id, .created, p));
        }

        // and the watch is the real one from then on
        try f.write("later/sub/c.txt", "three");
        try ledger.await(&f, &.{.{ .id = id, .sub_path = "later/sub/c.txt", .kind = .created }});
    }
}

test "a pending file is promoted with its file target" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();

        const target = try f.path("later.txt");
        defer std.testing.allocator.free(target);
        const id = try wait.add(&f.watcher, f.io, target, .{ .pending = true });
        try f.write("later.txt", "one");

        var found = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                if (event.id != id or event.kind != .created or
                    !std.mem.eql(u8, event.path, target)) continue;
                try expect.equal(lookout.Target.file, event.target);
                found = true;
            }
        }
        try wait.seen(&f.watcher, found);
    }
}

test "what happens to the ancestor of a pending watch is not reported" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();

        const gpa = std.testing.allocator;
        const target = try f.path("later");
        defer gpa.free(target);
        _ = try wait.add(&f.watcher, f.io, target, .{ .pending = true });

        // The watch is parked on the directory the path will appear in,
        // which is busy with things the caller never asked about.
        try f.write("noise.txt", "one");
        try f.tmp.dir.createDirPath(std.testing.io, "other");
        try f.write("other/more.txt", "two");

        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.running()) {
            try expect.equal(@as(usize, 0), (try pace.poll(f.io, ms(200))).len);
        }

        try f.tmp.dir.createDirPath(std.testing.io, "later");
        try f.expectEvent("later", .created);
    }
}

test "a pending watch holds one watch and gives it back" {
    const io = std.testing.io;
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();

        const gpa = std.testing.allocator;
        const target = try f.path("later");
        defer gpa.free(target);

        const id = try wait.add(&f.watcher, f.io, target, .{ .pending = true });
        // Parked on an ancestor is still one watch, and one registration
        // -- a caller counting what it holds sees the same thing before
        // and after the path appears.
        try expect.equal(@as(usize, 1), f.watcher.stats().watches);
        try std.testing.expect(f.watcher.stats().registrations >= 1);

        f.watcher.remove(io, id);
        try expect.equal(@as(usize, 0), f.watcher.stats().watches);
        try expect.equal(@as(usize, 0), f.watcher.stats().registrations);

        // And nothing is left waiting for it: the path appearing now is
        // nobody's business.
        try f.tmp.dir.createDirPath(std.testing.io, "later");
        try f.expectQuiet();
    }
}

test "a pending watch on a path that is already there is an ordinary watch" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{ .pending = true });
        // No creation is reported for something that was already there.
        for (try f.watcher.poll(f.io, ms(200))) |event| {
            try std.testing.expect(event.kind != .created);
        }
        try f.write("a.txt", "one");
        try f.expectEvent("a.txt", .created);
    }
}

/// Every event a test saw, by watch, path and kind, so a test about
/// two watches can say both that each heard what it should and that
/// neither heard anything twice or anything that was the other's.
const Ledger = struct {
    const Key = struct { id: lookout.WatchId, kind: Kind, path: []u8 };
    seen: std.ArrayList(Key) = .empty,

    fn deinit(l: *Ledger) void {
        for (l.seen.items) |key| std.testing.allocator.free(key.path);
        l.seen.deinit(std.testing.allocator);
        l.* = undefined;
    }

    fn note(l: *Ledger, events: []const lookout.Event) !void {
        for (events) |event| {
            trace.log("suite ledger id={d} {s} {s}", .{ event.id.raw(), @tagName(event.kind), event.path });
            try l.seen.append(std.testing.allocator, .{
                .id = event.id,
                .kind = event.kind,
                .path = try std.testing.allocator.dupe(u8, event.path),
            });
        }
    }

    fn count(l: *const Ledger, id: lookout.WatchId, kind: Kind, path: []const u8) usize {
        var n: usize = 0;
        for (l.seen.items) |key| {
            if (key.id == id and key.kind == kind and std.mem.eql(u8, key.path, path)) n += 1;
        }
        return n;
    }

    /// Fails if an event of one of `kinds` was reported, with everything
    /// that was and what the system told the backend.
    fn without(l: *const Ledger, f: *Fixture, kinds: []const Kind) !void {
        for (l.seen.items) |key| {
            if (std.mem.findScalar(Kind, kinds, key.kind) == null) continue;
            std.debug.print("{t}: {t} was reported at {s}\n", .{ f.watcher.backend(), key.kind, key.path });
            for (l.seen.items) |seen| std.debug.print("  seen: watch {d} {t} {s}\n", .{ seen.id.raw(), seen.kind, seen.path });
            wait.describe(&f.watcher, f.root);
            wait.describeWatcher("watched", &f.watcher);
            return error.EventNotWanted;
        }
    }

    fn any(l: *const Ledger, id: lookout.WatchId) bool {
        for (l.seen.items) |key| if (key.id == id) return true;
        return false;
    }

    /// Polls into the ledger until every one of `wants` has been seen at
    /// least once, or gives up.
    fn await(l: *Ledger, f: *Fixture, wants: []const Want) !void {
        const gpa = std.testing.allocator;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        // Ends by returning: a wait for the events themselves.
        while (try pace.until(false)) {
            try l.note(try pace.poll(f.io, ms(200)));
            var all = true;
            for (wants) |want| {
                const p = try f.path(want.sub_path);
                defer gpa.free(p);
                if (l.count(want.id, want.kind, p) == 0) all = false;
            }
            if (all) return;
        }
        for (wants) |want| {
            const p = try f.path(want.sub_path);
            defer gpa.free(p);
            if (l.count(want.id, want.kind, p) == 0) {
                std.debug.print("{s}: no {s} for watch {d} at {s}\n", .{
                    @tagName(f.watcher.backend()), @tagName(want.kind), want.id.raw(), p,
                });
                // The directory the change was made in, as the system shows
                // it now: an overflow is wanted at the directory itself.
                wait.describe(&f.watcher, if (want.kind == .overflow) p else std.Io.Dir.path.dirname(p) orelse p);
            }
        }
        // What was seen instead says why: a red on a host this suite runs
        // on rarely is read from it.
        for (l.seen.items) |key| std.debug.print("  seen: watch {d} {s} {s}\n", .{ key.id.raw(), @tagName(key.kind), key.path });
        return wait.missed(&f.watcher);
    }

    /// Polls into the ledger until the watcher has been quiet for a
    /// while, so that a claim about what was not reported is made after
    /// everything that was.
    fn drain(l: *Ledger, f: *Fixture) !void {
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.running()) try l.note(try pace.poll(f.io, ms(200)));
    }

    const Want = struct { id: lookout.WatchId, sub_path: []const u8, kind: Kind };
};

test "a pending watch does not take the folder it waits in" {
    // Both orders: the folder watched after the pending watch parked on
    // it, and before. A parked watch used to count as a watch of the
    // folder, so the first order failed with `PathAlreadyWatched`, and
    // in the second the pending watch parked on nothing at all.
    for ([_]bool{ true, false }) |pending_first| for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        try f.tmp.dir.createDirPath(io, "dir");
        const dir = try f.path("dir");
        defer gpa.free(dir);
        const later = try f.path("dir/later");
        defer gpa.free(later);

        var waiting: lookout.WatchId = undefined;
        var folder: lookout.WatchId = undefined;
        if (pending_first) {
            waiting = try wait.add(&f.watcher, f.io, later, .{ .pending = true });
            folder = try wait.add(&f.watcher, f.io, dir, .{});
        } else {
            folder = try wait.add(&f.watcher, f.io, dir, .{});
            waiting = try wait.add(&f.watcher, f.io, later, .{ .pending = true });
        }
        // Parked with a registration of its own on the folder, not on
        // nothing: the kernel tells it when its path appears, rather than
        // the next poll happening to look.
        try std.testing.expect(f.watcher.table.get(waiting).?.registered != null);
        try expect.failure(error.PathAlreadyWatched, wait.add(&f.watcher, f.io, dir, .{}));
        try f.settle();

        var ledger: Ledger = .{};
        defer ledger.deinit();

        // The folder's own watch hears the folder; the parked one hears
        // nothing of it.
        try f.write("dir/a.txt", "one");
        try ledger.await(&f, &.{.{ .id = folder, .sub_path = "dir/a.txt", .kind = .created }});
        try std.testing.expect(!ledger.any(waiting));

        // The path appears: the parked watch is promoted and says so, and
        // the folder's watch hears its new entry.
        try f.tmp.dir.createDirPath(io, "dir/later");
        try ledger.await(&f, &.{
            .{ .id = waiting, .sub_path = "dir/later", .kind = .created },
            .{ .id = folder, .sub_path = "dir/later", .kind = .created },
        });
        try expect.equal(@as(usize, 2), f.watcher.stats().watches);
        try f.settle();

        // Both are real watches now, each of its own path.
        try f.write("dir/later/b.txt", "two");
        try f.write("dir/c.txt", "three");
        try ledger.await(&f, &.{
            .{ .id = waiting, .sub_path = "dir/later/b.txt", .kind = .created },
            .{ .id = folder, .sub_path = "dir/c.txt", .kind = .created },
        });

        // And each is told when its own path goes, whichever of the two
        // registrations the system reports first.
        try f.tmp.dir.deleteTree(io, "dir");
        try ledger.await(&f, &.{
            .{ .id = waiting, .sub_path = "dir/later", .kind = .removed },
            .{ .id = folder, .sub_path = "dir", .kind = .removed },
        });
        try f.settle();

        // Nothing heard twice, and nothing heard by the wrong watch.
        for (ledger.seen.items) |key| {
            if (key.kind == .created or key.kind == .removed) {
                try expect.equal(@as(usize, 1), ledger.count(key.id, key.kind, key.path));
            }
            if (key.id == waiting) {
                try std.testing.expect(std.mem.startsWith(u8, key.path, later));
            }
        }
    };
}

test "two pending watches may wait in one folder" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        const gpa = std.testing.allocator;
        const one = try f.path("one");
        defer gpa.free(one);
        const two = try f.path("two");
        defer gpa.free(two);

        const first = try wait.add(&f.watcher, f.io, one, .{ .pending = true });
        const second = try wait.add(&f.watcher, f.io, two, .{ .pending = true });
        try std.testing.expect(f.watcher.table.get(first).?.registered != null);
        try std.testing.expect(f.watcher.table.get(second).?.registered != null);

        var ledger: Ledger = .{};
        defer ledger.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "two");
        try ledger.await(&f, &.{.{ .id = second, .sub_path = "two", .kind = .created }});
        try std.testing.expect(!ledger.any(first));
        try f.tmp.dir.createDirPath(std.testing.io, "one");
        try ledger.await(&f, &.{.{ .id = first, .sub_path = "one", .kind = .created }});
    }
}

test "the path a pending watch waits for is taken by it" {
    // The path appears, and before any `poll` has promoted the waiting
    // watch the caller asks for it again. That `add` used to succeed, and
    // the promotion that followed put a second registration on the path,
    // so every change inside it was reported under two ids.
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        const gpa = std.testing.allocator;
        const later = try f.path("later");
        defer gpa.free(later);

        const waiting = try wait.add(&f.watcher, f.io, later, .{ .pending = true });
        // Before it appears, a second wait for it is refused.
        try expect.failure(error.PathAlreadyWatched, wait.add(&f.watcher, f.io, later, .{ .pending = true }));

        try f.tmp.dir.createDirPath(std.testing.io, "later");
        // After it appears and before the promotion, so is a watch of it.
        try expect.failure(error.PathAlreadyWatched, wait.add(&f.watcher, f.io, later, .{}));
        try expect.failure(error.PathAlreadyWatched, wait.add(&f.watcher, f.io, later, .{ .pending = true }));
        try expect.equal(@as(usize, 1), f.watcher.stats().watches);

        var ledger: Ledger = .{};
        defer ledger.deinit();
        try ledger.await(&f, &.{.{ .id = waiting, .sub_path = "later", .kind = .created }});
        try f.settle();
        const registrations = f.watcher.stats().registrations;
        // And after the promotion too.
        try expect.failure(error.PathAlreadyWatched, wait.add(&f.watcher, f.io, later, .{}));
        try expect.equal(registrations, f.watcher.stats().registrations);

        try f.write("later/a.txt", "one");
        try ledger.await(&f, &.{.{ .id = waiting, .sub_path = "later/a.txt", .kind = .created }});
        try ledger.drain(&f);
        for (ledger.seen.items) |key| {
            try expect.equal(waiting, key.id);
            try expect.equal(@as(usize, 1), ledger.count(key.id, key.kind, key.path));
        }
    }
}

test "a pending path that leads to one already watched is not watched twice" {
    // A symbolic link appears on the way to the path a watch waits for,
    // and leads to a path another watch has. An `add` of the link is
    // refused as that path; the promotion is refused the same way,
    // rather than registering the path a second time under another name.
    // Windows makes a symbolic link only with a privilege a test cannot
    // count on.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        try f.tmp.dir.createDirPath(io, "real/inside");
        const real = try f.path("real/inside");
        defer gpa.free(real);
        const through = try f.path("link/inside");
        defer gpa.free(through);

        const held = try wait.add(&f.watcher, f.io, real, .{});
        try f.settle();
        const registrations = f.watcher.stats().registrations;
        const waiting = try wait.add(&f.watcher, f.io, through, .{ .pending = true });

        try f.tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });
        try expect.failure(error.PathAlreadyWatched, wait.add(&f.watcher, f.io, through, .{}));

        var ledger: Ledger = .{};
        defer ledger.deinit();
        try ledger.await(&f, &.{.{ .id = waiting, .sub_path = "real/inside", .kind = .unwatched }});
        try expect.equal(@as(usize, 0), ledger.count(waiting, .created, real));
        try expect.equal(@as(usize, 0), ledger.count(waiting, .created, through));
        try expect.equal(registrations, f.watcher.stats().registrations);
        try expect.equal(@as(usize, 2), f.watcher.stats().watches);

        // Changes inside are reported once, to the watch that has them.
        try f.write("real/inside/a.txt", "one");
        try ledger.await(&f, &.{.{ .id = held, .sub_path = "real/inside/a.txt", .kind = .created }});
        try ledger.drain(&f);
        for (ledger.seen.items) |key| {
            if (key.id == waiting) try expect.equal(Kind.unwatched, key.kind);
        }

        // The id stays valid until it is removed.
        const infos = try f.watcher.watches(gpa);
        defer gpa.free(infos);
        var found = false;
        for (infos) |info| {
            if (info.id != waiting) continue;
            found = true;
            try std.testing.expect(!info.waiting);
            try std.testing.expectEqualStrings(real, info.path);
            try std.testing.expectEqualStrings(through, info.requested);
        }
        try std.testing.expect(found);
        f.watcher.remove(io, waiting);
        try expect.equal(@as(usize, 1), f.watcher.stats().watches);
    }
}

test "a folder shared with a pending watch keeps its entry budget" {
    for (backends) |backend| {
        var f = try Fixture.initOptions(.{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .max_dir_entries = 2,
        });
        defer f.deinit();
        const gpa = std.testing.allocator;
        const later = try f.path("later");
        defer gpa.free(later);

        // Parked first, so on `inotify` it is the first owner of the one
        // kernel watch the two share, and it leaves every entry but its
        // own out. The count is the folder's, not the parked watch's.
        _ = try wait.add(&f.watcher, f.io, later, .{ .pending = true });
        const folder = try wait.add(&f.watcher, f.io, f.root, .{});
        for (0..6) |i| {
            var name: [8]u8 = undefined;
            try f.write(std.mem.print(&name, "f{d}", .{i}) catch unreachable, "x");
        }

        var ledger: Ledger = .{};
        defer ledger.deinit();
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(ledger.count(folder, .overflow, f.root) != 0)) {
            try ledger.note(try pace.poll(f.io, ms(200)));
        }
        if (ledger.count(folder, .overflow, f.root) == 0) return wait.missed(&f.watcher);
        try std.testing.expect(ledger.count(folder, .overflow, f.root) > 0);
    }
}

test "a folder a pending watch alone held is counted true for the watch taken there next" {
    // While only a pending watch is parked on a folder, it keeps its own
    // name and lets every other change there go by -- and on `inotify`
    // the folder's count went by with them. A directory watch taken on
    // the folder after it found the folder counted already, took that
    // count as it was, and was told nothing when the folder passed its
    // budget.
    for (backends) |backend| {
        var f = try Fixture.initOptions(.{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .max_dir_entries = 2,
        });
        defer f.deinit();
        const gpa = std.testing.allocator;
        const later = try f.path("later");
        defer gpa.free(later);

        _ = try wait.add(&f.watcher, f.io, later, .{ .pending = true });
        try f.settle();
        // two entries while only the parked watch is there: at the budget
        try f.write("f0", "x");
        try f.write("f1", "x");
        try f.settle();

        const folder = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.settle();
        // the third is past it
        try f.write("f2", "x");
        var ledger: Ledger = .{};
        defer ledger.deinit();
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(ledger.count(folder, .overflow, f.root) != 0)) {
            try ledger.note(try pace.poll(f.io, ms(200)));
        }
        if (ledger.count(folder, .overflow, f.root) == 0) return wait.missed(&f.watcher);
        try std.testing.expect(ledger.count(folder, .overflow, f.root) > 0);
    }
}

test "a watch that does not walk into a folder leaves the folder's count to the watches that do" {
    // A recursive watch counts every folder below its root. A second
    // watch on a folder above one of those -- one that does not recurse,
    // or a pending watch parked there for a name in it -- walks that
    // folder's entries and not the folders among them. FSEvents started a
    // fresh count of each such folder anyway, found nothing in it, and so
    // the recursive watch counted the folder from nothing and was never
    // told it was past its budget.
    for (backends) |backend| {
        for ([_]bool{ false, true }) |parked| {
            var f = try Fixture.initOptions(.{
                .backend = backend,
                .poll_interval = .fromMilliseconds(20),
                .max_dir_entries = 4,
            });
            defer f.deinit();
            const gpa = std.testing.allocator;
            try f.tmp.dir.createDirPath(std.testing.io, "mid/sub");
            for ([_][]const u8{ "mid/sub/a", "mid/sub/b", "mid/sub/c" }) |name| try f.write(name, "x");
            const mid = try f.path("mid");
            defer gpa.free(mid);
            const sub = try f.path("mid/sub");
            defer gpa.free(sub);
            const later = try f.path("mid/later/x");
            defer gpa.free(later);

            const tree = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });
            try f.settle();
            _ = if (parked)
                try wait.add(&f.watcher, f.io, later, .{ .pending = true })
            else
                try wait.add(&f.watcher, f.io, mid, .{});
            try f.settle();

            // Five entries in a folder of four.
            try f.write("mid/sub/d", "x");
            try f.write("mid/sub/e", "x");
            var ledger: Ledger = .{};
            defer ledger.deinit();
            var pace: wait.Pace = try .start(&f.watcher);
            defer pace.end();
            while (try pace.until(ledger.count(tree, .overflow, f.root) + ledger.count(tree, .overflow, sub) != 0)) {
                try ledger.note(try pace.poll(f.io, ms(200)));
            }
            if (ledger.count(tree, .overflow, f.root) + ledger.count(tree, .overflow, sub) == 0) return wait.missed(&f.watcher);
            std.testing.expect(ledger.count(tree, .overflow, f.root) + ledger.count(tree, .overflow, sub) > 0) catch |err| {
                std.debug.print("{s}, parked {}: no overflow\n", .{ @tagName(backend), parked });
                return err;
            };
        }
    }
}

test "a count a parked watch held past the folder's own watch is not taken up stale" {
    // While a folder's own watch is there, a pending watch parked in it
    // reaches it too, and on FSEvents and Windows that keeps the folder's
    // count when the folder's watch goes. The parked watch hears only its
    // own name, so the count stops moving; the next watch taken on the
    // folder counts it again rather than take it as it is.
    for (backends) |backend| {
        var f = try Fixture.initOptions(.{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .max_dir_entries = 3,
        });
        defer f.deinit();
        const gpa = std.testing.allocator;
        const later = try f.path("later/x");
        defer gpa.free(later);

        const first = try wait.add(&f.watcher, f.io, f.root, .{});
        _ = try wait.add(&f.watcher, f.io, later, .{ .pending = true });
        try f.settle();
        f.watcher.remove(f.io, first);
        // Three entries while only the parked watch is there: at the budget.
        for ([_][]const u8{ "f0", "f1", "f2" }) |name| try f.write(name, "x");
        try f.settle();

        const again = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.settle();
        // The fourth is past it.
        try f.write("f3", "x");
        var ledger: Ledger = .{};
        defer ledger.deinit();
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(ledger.count(again, .overflow, f.root) != 0)) {
            try ledger.note(try pace.poll(f.io, ms(200)));
        }
        if (ledger.count(again, .overflow, f.root) == 0) return wait.missed(&f.watcher);
        std.testing.expect(ledger.count(again, .overflow, f.root) > 0) catch |err| {
            std.debug.print("{s}: no overflow\n", .{@tagName(backend)});
            return err;
        };
    }
}

test "a folder several watches share is counted once against its budget" {
    // One folder reached by three watches: its parent's, recursive; its
    // own; and a pending one parked in it. Windows and FSEvents hand each
    // watch its own copy of every change, and each copy was counted, so
    // the folder reached its budget at a fraction of its size -- and
    // FSEvents counted what was already there once per watch taken on it.
    for (backends) |backend| {
        var f = try Fixture.initOptions(.{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .max_dir_entries = 4,
        });
        defer f.deinit();
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        try f.tmp.dir.createDirPath(io, "dir");
        try f.write("dir/f0", "x");
        try f.write("dir/f1", "x");
        const dir = try f.path("dir");
        defer gpa.free(dir);
        const later = try f.path("dir/later");
        defer gpa.free(later);

        const tree = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });
        const folder = try wait.add(&f.watcher, f.io, dir, .{});
        const waiting = try wait.add(&f.watcher, f.io, later, .{ .pending = true });
        try f.settle();

        var ledger: Ledger = .{};
        defer ledger.deinit();

        // Four entries: at the budget and not past it.
        try f.write("dir/f2", "x");
        try f.tmp.dir.createDirPath(io, "dir/later");
        try ledger.await(&f, &.{
            .{ .id = tree, .sub_path = "dir/f2", .kind = .created },
            .{ .id = tree, .sub_path = "dir/later", .kind = .created },
            .{ .id = folder, .sub_path = "dir/f2", .kind = .created },
            .{ .id = folder, .sub_path = "dir/later", .kind = .created },
            .{ .id = waiting, .sub_path = "dir/later", .kind = .created },
        });
        try ledger.drain(&f);
        for (ledger.seen.items) |key| {
            if (key.kind == .overflow) {
                std.debug.print("{s}: watch {d} overflowed at {s} with four entries under a budget of four\n", .{
                    @tagName(backend), key.id.raw(), key.path,
                });
            }
            try std.testing.expect(key.kind != .overflow);
        }

        // The fifth is past it, and both watches the folder belongs to
        // are told.
        try f.write("dir/f3", "x");
        try ledger.await(&f, &.{
            .{ .id = tree, .sub_path = "", .kind = .overflow },
            .{ .id = folder, .sub_path = "dir", .kind = .overflow },
        });
    }
}

test "a watch on a file holds no entry budget for its folder" {
    // A watch on a file is about one entry, not a directory's entries:
    // no backend reads the folder's listing for it, and none tells it
    // when the folder is past the budget. Windows and FSEvents read the
    // file's folder to see the file, and they counted the folder through
    // that watch -- seeded from disk, then moved only by the file's own
    // comings and goings -- so a count the file watch held outlived the
    // folder's own watch and was taken up, stale, by the next one.
    for (backends) |backend| {
        var f = try Fixture.initOptions(.{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .max_dir_entries = 4,
        });
        defer f.deinit();
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        try f.tmp.dir.createDirPath(io, "dir");
        try f.write("dir/file", "x");
        try f.write("dir/a", "x");
        const dir = try f.path("dir");
        defer gpa.free(dir);
        const file = try f.path("dir/file");
        defer gpa.free(file);

        const first = try wait.add(&f.watcher, f.io, dir, .{});
        const single = try wait.add(&f.watcher, f.io, file, .{});
        try f.settle();
        f.watcher.remove(io, first);

        // Two entries more while only the file is watched: four, at the
        // budget. The file's watch hears nothing of them.
        try f.write("dir/b", "x");
        try f.write("dir/c", "x");
        try f.settle();

        var ledger: Ledger = .{};
        defer ledger.deinit();
        const again = try wait.add(&f.watcher, f.io, dir, .{});
        try ledger.drain(&f);
        try expect.equal(@as(usize, 0), ledger.count(again, .overflow, dir));

        // The fifth is past it: the folder's watch is told, and the
        // file's is not. Where a watch is told of a count, every watch
        // it is for is told by the same change, so the file's watch
        // would be in what has been read by now. (A listing backend says
        // it again on every look while the folder stays too big, so this
        // does not wait for quiet.) A listing backend reads the folder
        // only as far as the budget, in the order the file system lists
        // it, so whether `d` is among what it read is that order's
        // (ext4's hash order, APFS's sorted one): it is promised the
        // overflow alone, as `Options.max_dir_entries` says.
        try f.write("dir/d", "x");
        const told: []const Ledger.Want = &.{
            .{ .id = again, .sub_path = "dir", .kind = .overflow },
            .{ .id = again, .sub_path = "dir/d", .kind = .created },
        };
        const listing = backend == .kqueue or backend == .poll;
        try ledger.await(&f, if (listing) told[0..1] else told);
        try expect.equal(@as(usize, 0), ledger.count(single, .overflow, file));
    }
}

test "adding a path that does not exist fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var watcher: Watcher = try .init(gpa, std.testing.io, .{});
    defer watcher.deinit(io);
    try expect.failure(
        error.FileNotFound,
        wait.add(&watcher, io, "lookout-no-such-path-exists-here", .{}),
    );
}

test "polling a watcher with nothing to report returns nothing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var watcher: Watcher = try .init(gpa, std.testing.io, .{ .poll_interval = .fromMilliseconds(20) });
    defer watcher.deinit(io);
    try expect.equal(@as(usize, 0), (try watcher.poll(io, ms(100))).len);
}

test "the watched path's own removal is reported against it" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "target");

        const target = try f.path("target");
        defer std.testing.allocator.free(target);
        _ = try wait.add(&f.watcher, f.io, target, .{});
        try f.settle();

        try f.tmp.dir.deleteDir(std.testing.io, "target");
        try f.expectEvent("target", .removed);
    }
}

test "the watched path's own move is reported in the shape the backend documents" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "target");

        const target = try f.path("target");
        defer std.testing.allocator.free(target);
        _ = try wait.add(&f.watcher, f.io, target, .{});
        try f.settle();

        try f.tmp.dir.rename("target", f.tmp.dir, "moved", std.testing.io);

        // Three shapes, one fact: the watched path is no longer at the
        // name it was added under. Which one a backend produces is
        // `lookout.reportsRootMove`, and each is asserted rather than
        // accepted either way, so the table in the README cannot go
        // stale without the suite saying so -- the silence included,
        // which is the one a caller would otherwise wait out.
        switch (lookout.reportsRootMove(backend)) {
            .renamed => try f.expectEvent("target", .renamed),
            .removed => try f.expectEvent("target", .removed),
            .silent => {
                var pace: wait.Pace = try .start(&f.watcher);
                defer pace.end();
                while (try pace.running()) {
                    for (try pace.poll(f.io, ms(200))) |event| {
                        try std.testing.expect(!std.mem.eql(u8, event.path, target));
                    }
                }
            },
        }
    }
}

test "Windows retires a renamed root before reporting stale child paths" {
    if (!lookout.supported(.windows)) return error.SkipZigTest;

    var f = try Fixture.init(.windows);
    defer f.deinit();
    try f.tmp.dir.createDirPath(std.testing.io, "target");
    const target = try f.path("target");
    defer std.testing.allocator.free(target);
    _ = try wait.add(&f.watcher, f.io, target, .{ .recursive = true });
    try f.settle();

    try f.tmp.dir.rename("target", f.tmp.dir, "moved", std.testing.io);
    try f.write("moved/child.txt", "one");

    var unwatched = false;
    var pace: wait.Pace = try .start(&f.watcher);
    defer pace.end();
    while (try pace.until(unwatched)) {
        for (try pace.poll(f.io, ms(200))) |event| {
            if (event.kind == .unwatched and std.mem.eql(u8, event.path, target)) {
                unwatched = true;
            } else {
                try std.testing.expect(!std.mem.startsWith(u8, event.path, target));
            }
        }
    }
    try wait.seen(&f.watcher, unwatched);
    try expect.equal(@as(usize, 0), f.watcher.stats().registrations);
}

test "stats count what the watcher holds" {
    const io = std.testing.io;
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "sub");

        try expect.equal(@as(usize, 0), f.watcher.stats().watches);
        try expect.equal(@as(usize, 0), f.watcher.stats().registrations);

        const id = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });
        const added = f.watcher.stats();
        try expect.equal(@as(usize, 1), added.watches);
        // How many registrations one watch costs is the whole difference
        // between the backends -- one stream, one handle, or one per
        // directory -- so the contract is only that it holds at least one
        // and releases all of them.
        try std.testing.expect(added.registrations >= 1);

        f.watcher.remove(io, id);
        const removed = f.watcher.stats();
        try expect.equal(@as(usize, 0), removed.watches);
        try expect.equal(@as(usize, 0), removed.registrations);
    }
}

test "an event carries when it was seen" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{});

        const before: std.Io.Timestamp = .now(std.testing.io, .awake);
        try f.write("a.txt", "one");
        try f.expectEvent("a.txt", .created);
        const after: std.Io.Timestamp = .now(std.testing.io, .awake);

        var found = false;
        for (f.watcher.batch.events.items) |event| {
            if (event.kind != .created) continue;
            try std.testing.expect(event.time.nanoseconds >= before.nanoseconds);
            try std.testing.expect(event.time.nanoseconds <= after.nanoseconds);
            found = true;
        }
        try std.testing.expect(found);
    }
}

test "a symbolic link is an entry, not a doorway" {
    // Creating one on Windows needs a privilege the CI runner does not
    // have, and the claim being tested is about the POSIX backends.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;

    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "real");
        try f.tmp.dir.symLink(std.testing.io, "real", "link", .{ .is_directory = true });

        _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });
        try f.settle();

        try f.write("real/inside.txt", "one");
        try f.expectEvent("real/inside.txt", .created);

        // The same file is reachable through the link. A watcher that
        // followed links would report it twice, under two names, and a
        // watch would silently widen into a tree nobody asked for.
        const gpa = std.testing.allocator;
        const through_link = try f.path("link");
        defer gpa.free(through_link);
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.running()) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(!std.mem.startsWith(u8, event.path, through_link) or
                    event.path.len == through_link.len);
            }
        }
    }
}

test "debouncing reports one event per path carrying the kind seen last" {
    // The poll backend only: this is about the clock, and the clock is
    // the one thing a kernel backend adds jitter to. What is being
    // tested lives in `Batch` and is the same code under every backend.
    var f = try Fixture.initOptions(.{
        .backend = .poll,
        .poll_interval = .fromMilliseconds(20),
        .debounce = .fromMilliseconds(300),
        .latency = .fromMilliseconds(0),
    });
    defer f.deinit();
    _ = try wait.add(&f.watcher, f.io, f.root, .{});

    const gpa = std.testing.allocator;
    const wanted = try f.path("a.txt");
    defer gpa.free(wanted);

    // The file appears and is then written. Coalescing would report
    // `created`, which outranks `modified`; a debounce reports the end
    // state, which is the whole point of having both.
    try f.write("a.txt", "one");
    try expect.equal(@as(usize, 0), (try f.watcher.poll(f.io, ms(100))).len);
    try f.write("a.txt", "one and two");

    var seen: usize = 0;
    var kind: Kind = undefined;
    var pace: wait.Pace = try .start(&f.watcher);
    defer pace.end();
    while (try pace.until(seen != 0)) {
        for (try pace.poll(f.io, ms(100))) |event| {
            if (!std.mem.eql(u8, event.path, wanted)) continue;
            kind = event.kind;
            seen += 1;
        }
    }
    if (seen == 0) return wait.missed(&f.watcher);
    try expect.equal(@as(usize, 1), seen);
    try expect.equal(Kind.modified, kind);
}

test "a watcher torn down with deliveries in flight does not outlive them" {
    for (backends) |backend| {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        for (0..60) |_| {
            var tmp = std.testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
            defer gpa.free(root);

            var watcher: Watcher = try .init(gpa, std.testing.io, .{
                .backend = backend,
                .poll_interval = .fromMilliseconds(20),
            });
            _ = try wait.add(&watcher, io, root, .{ .recursive = true });

            // A burst that is never polled for, so that whatever the
            // operating system delivers is still in flight when the
            // watcher goes away. Anything the watcher hands to a thread
            // it does not own has to be finished with before the memory
            // behind it is released.
            for (0..24) |j| {
                var name: [16]u8 = undefined;
                try tmp.dir.writeFile(io, .{
                    .sub_path = std.mem.print(&name, "f{d}", .{j}) catch unreachable,
                    .data = "x",
                });
            }
            watcher.deinit(io);
        }
    }
}

test "watches taken and dropped in quick succession keep working" {
    for (backends) |backend| {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        for (0..60) |i| {
            var tmp = std.testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
            defer gpa.free(root);

            var watcher: Watcher = try .init(gpa, std.testing.io, .{
                .backend = backend,
                .poll_interval = .fromMilliseconds(20),
            });
            defer watcher.deinit(io);
            _ = try wait.add(&watcher, io, root, .{});

            try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
            const wanted = try std.Io.Dir.path.join(gpa, &.{ root, "a.txt" });
            defer gpa.free(wanted);

            // Every watch has to work, not most of them. A registration
            // the operating system accepted and then did nothing with is
            // a watch that is silent for the life of the program, which
            // is the worst thing a watcher can be.
            var found = false;
            var pace: wait.Pace = try .start(&watcher);
            defer pace.end();
            while (try pace.until(found)) {
                for (try pace.poll(io, ms(100))) |event| {
                    if (std.mem.eql(u8, event.path, wanted)) found = true;
                }
            }
            if (!found) {
                std.debug.print("watch {d} on {s} reported nothing\n", .{ i, root });
                return error.WatchWentSilent;
            }
        }
    }
}

test "the watch limit is one error, named the same on every backend" {
    // Exhausting the limit takes a machine configured to have a small
    // one, which a test may not assume. What a test can hold is the
    // shape: one error, in the set `add` publishes, whichever backend is
    // underneath -- so a caller writes one arm and not five.
    const set = @typeInfo(Watcher.AddError).error_set.error_names.?;
    var named = false;
    for (set) |name| {
        if (std.mem.eql(u8, name, "WatchLimitReached")) named = true;
    }
    try std.testing.expect(named);
}

test "an event says whether the path is a file or a directory" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });

        const gpa = std.testing.allocator;
        const dir_path = try f.path("made");
        defer gpa.free(dir_path);
        const file_path = try f.path("made/a.txt");
        defer gpa.free(file_path);

        try f.tmp.dir.createDirPath(std.testing.io, "made");
        try f.write("made/a.txt", "one");

        var dir_target: ?lookout.Target = null;
        var file_target: ?lookout.Target = null;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(dir_target != null and file_target != null)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                if (std.mem.eql(u8, event.path, dir_path)) dir_target = event.target;
                if (std.mem.eql(u8, event.path, file_path)) file_target = event.target;
            }
        }
        if ((dir_target == null or file_target == null)) return wait.missed(&f.watcher);
        // "From the path" is not an answer once the path is gone, which
        // is why this is on the event and not left to the caller.
        try expect.equal(lookout.Target.directory, dir_target.?);
        try expect.equal(lookout.Target.file, file_target.?);
    }
}

test "a watch that cannot cover a subtree says so instead of going quiet" {
    // Running as a user who is refused nothing makes an unreadable
    // directory readable, and there is nothing to report.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const euid = if (builtin.link_libc)
        std.c.geteuid()
    else
        std.os.linux.geteuid();
    if (euid == 0) return error.SkipZigTest;

    for (backends) |backend| {
        // Only the backends that register each directory themselves can
        // be refused one; the two that recurse in the kernel are told
        // about the tree whether they could open it or not.
        if (!lookout.prunesIgnored(backend)) continue;

        var f = try Fixture.init(backend);
        defer f.deinit();
        const io = std.testing.io;
        // Made open, then closed: a directory created with no permissions
        // at all is one a filesystem that looks at what it made (FreeBSD's
        // 9p client on a host's share) may refuse to have created.
        try f.tmp.dir.createDir(io, "closed", .default_dir);
        try f.tmp.dir.setFilePermissions(io, "closed", .fromMode(0o000), .{});
        // Put it back before the fixture tries to delete the tree.
        defer f.tmp.dir.setFilePermissions(io, "closed", .default_dir, .{}) catch {};

        _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });

        // A subtree lookout cannot see into is a hole in the watch. It
        // used to be swallowed, and the only sign of it was a part of
        // the tree that never reported anything.
        try f.expectEvent("closed", .unwatched);
    }
}

test "a watcher can be woken from another thread" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{});

        const Waker = struct {
            watcher: *Watcher,
            calls: std.atomic.Value(usize) = .init(0),
            const Self = @This();

            fn run(self: *Self) void {
                nap(100);
                _ = self.calls.fetchAdd(1, .release);
                self.watcher.wake();
            }
        };
        var waker: Waker = .{ .watcher = &f.watcher };
        const thread = try std.Thread.spawn(.{}, Waker.run, .{&waker});
        defer thread.join();

        // Nothing is going to happen to the tree, so without the wake
        // this blocks for as long as the caller is prepared to wait --
        // and with `null`, forever.
        const events = try f.watcher.poll(f.io, .none);
        try expect.equal(@as(usize, 0), events.len);
        try expect.equal(@as(usize, 1), waker.calls.load(.acquire));

        // And the watcher still works afterwards.
        try f.write("a.txt", "one");
        try f.expectEvent("a.txt", .created);
    }
}

/// A task that waits for `go` without touching `std.Io`, so a
/// cancellation requested meanwhile is still pending when it calls
/// `then`, and then calls it once.
fn Held(comptime Result: type, comptime then: anytype) type {
    return struct {
        watcher: *Watcher,
        path: []const u8 = "",
        go: std.atomic.Value(bool) = .init(false),

        const Self = @This();

        fn run(self: *Self) Result {
            while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
            return then(self);
        }

        /// Lets the task go from another thread, after `delay_ms`.
        fn release(self: *Self, delay_ms: i64) void {
            nap(delay_ms);
            self.go.store(true, .release);
        }
    };
}

fn addOnce(self: anytype) Watcher.AddError!lookout.WatchId {
    return self.watcher.add(std.testing.io, self.path, .{});
}

test "a cancellation requested before poll gathers no work" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{});
        // A cancel lands at every cancelation point, and every call is
        // counted.
        const fio = try shakedown.FaultIo.init(std.testing.allocator, std.testing.io, .{ .plan = &.{.{
            .at = .{ .nth = .{ .call = .checkCancel, .n = 1 } },
            .fault = .cancel,
            .times = 0,
        }} });
        defer fio.deinit();
        const revision = f.watcher.batch.revision;
        try expect.failure(error.Canceled, f.watcher.poll(fio.io(), ms(0)));
        try expect.equal(@as(u64, 1), fio.count(.checkCancel));
        try expect.equal(@as(u64, 0), fio.count(.now));
        try expect.equal(revision, f.watcher.batch.revision);
    }
}

test "a cancellation that arrives while a poll waits costs no event" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{});

        const Poller = struct {
            fn run(io: std.Io, watcher: *Watcher) Watcher.PollError![]const lookout.Event {
                return watcher.poll(io, .none);
            }
        };
        var future = std.testing.io.concurrent(Poller.run, .{ f.io, &f.watcher }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return error.SkipZigTest,
        };
        // The change comes after the cancellation has been asked for. The
        // cancellation ends the wait, and the change is found by the next
        // poll rather than lost with the one that was canceled.
        const Writer = struct {
            dir: std.Io.Dir,
            failed: ?std.Io.Dir.WriteFileError = null,

            const Self = @This();

            fn run(writer: *Self) void {
                nap(150);
                writer.dir.writeFile(std.testing.io, .{ .sub_path = "late.txt", .data = "x" }) catch |err| {
                    writer.failed = err;
                };
            }
        };
        try std.testing.io.sleep(.fromMilliseconds(30), .awake);
        var writer: Writer = .{ .dir = f.tmp.dir };
        {
            const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
            defer thread.join();
            try expect.failure(error.Canceled, future.cancel(std.testing.io));
        }
        if (writer.failed) |err| return err;
        // Handed out by the next poll rather than dropped with the one
        // that was canceled.
        try f.expectEvent("late.txt", .created);
    }
}

test "a cancellation ends a blocked poll without waiting for a change" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{});

        const Poller = struct {
            fn run(io: std.Io, watcher: *Watcher) Watcher.PollError![]const lookout.Event {
                return watcher.poll(io, .none);
            }
        };
        var future = std.testing.io.concurrent(Poller.run, .{ f.io, &f.watcher }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return error.SkipZigTest,
        };
        // The tree changes long after the cancellation. A poll that could
        // only be ended by a change would come back with this one and
        // report the cancellation after it.
        const Late = struct {
            dir: std.Io.Dir,
            wrote: std.atomic.Value(bool) = .init(false),
            failed: ?std.Io.Dir.WriteFileError = null,

            const Self = @This();

            fn run(late: *Self) void {
                nap(2_000);
                late.dir.writeFile(std.testing.io, .{ .sub_path = "late.txt", .data = "x" }) catch |err| {
                    late.failed = err;
                };
                late.wrote.store(true, .release);
            }
        };
        var late: Late = .{ .dir = f.tmp.dir };
        const thread = try std.Thread.spawn(.{}, Late.run, .{&late});
        errdefer thread.join();
        try std.testing.io.sleep(.fromMilliseconds(50), .awake);
        try expect.failure(error.Canceled, future.cancel(std.testing.io));
        try std.testing.expect(!late.wrote.load(.acquire));
        thread.join();
        if (late.failed) |err| return err;
    }
}

test "a poll made where cancellation is held back runs to its timeout" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.settle();

        const Poller = struct {
            fn run(io: std.Io, watcher: *Watcher) Watcher.PollError!void {
                const protection = io.swapCancelProtection(.blocked);
                defer _ = io.swapCancelProtection(protection);
                _ = try watcher.poll(io, ms(200));
            }
        };
        var future = std.testing.io.concurrent(Poller.run, .{ f.io, &f.watcher }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return error.SkipZigTest,
        };
        try future.cancel(std.testing.io);
    }
}

test "a wake answered at the start of a poll leaves the next poll waiting normally" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{});

        f.watcher.wake();
        try expect.equal(@as(usize, 0), (try f.watcher.poll(f.io, .none)).len);

        // Nothing is left over that would end the next poll early and
        // empty: it waits for the change it was given time for.
        const Later = struct {
            fixture: *Fixture,
            failed: ?anyerror = null,

            const Self = @This();

            fn run(later: *Self) void {
                nap(100);
                later.fixture.write("later.txt", "x") catch |err| {
                    later.failed = err;
                };
            }
        };
        var later: Later = .{ .fixture = &f };
        const thread = try std.Thread.spawn(.{}, Later.run, .{&later});
        // The poll returns with the write, however late it comes, up to
        // `Bounds.sentinel`. Empty before that is a wake left over, which
        // is what this test is for; empty at it is the system not
        // delivering, named, and never a hang.
        const bound = (wait.Bounds{}).sentinel;
        const began: std.Io.Timestamp = .now(std.testing.io, .awake);
        const events = f.watcher.poll(f.io, ms(bound));
        thread.join();
        if (later.failed) |err| return err;
        if ((try events).len == 0) {
            const waited = began.durationTo(.now(std.testing.io, .awake)).toMilliseconds();
            if (waited < bound) {
                std.debug.print("{t}: the poll after an answered wake returned empty after {d} ms, before the write\n", .{ backend, waited });
                return error.TestUnexpectedResult;
            }
            std.debug.print("{t}: no delivery within {d} ms of the write: the system did not deliver to its stream\n", .{ backend, bound });
            return error.DeliveryNotMade;
        }
    }
}

test "a cancellation requested before add is refused, and nothing is added" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();

        const Task = Held(Watcher.AddError!lookout.WatchId, addOnce);
        var task: Task = .{ .watcher = &f.watcher, .path = f.root };
        var future = std.testing.io.concurrent(Task.run, .{&task}) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return error.SkipZigTest,
        };
        const thread = try std.Thread.spawn(.{}, Task.release, .{ &task, 20 });
        defer thread.join();

        try expect.failure(error.Canceled, future.cancel(std.testing.io));
        const held = try f.watcher.watches(std.testing.allocator);
        defer std.testing.allocator.free(held);
        try expect.equal(@as(usize, 0), held.len);
    }
}

test "a polling task is stopped by a flag and a wake on every backend" {
    const io = std.testing.io;
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        _ = try wait.add(&f.watcher, f.io, f.root, .{});

        // The recipe `Watcher.wake` gives, as written there.
        const Task = struct {
            watcher: *Watcher,
            stopping: std.atomic.Value(bool) = .init(false),
            polls: usize = 0,
            entered: std.atomic.Value(bool) = .init(false),

            const Self = @This();

            fn run(self: *Self) Watcher.PollError!void {
                while (!self.stopping.load(.acquire)) {
                    self.entered.store(true, .release);
                    _ = try self.watcher.poll(io, .none);
                    self.polls += 1;
                }
            }
        };
        var task: Task = .{ .watcher = &f.watcher };
        var future = std.testing.io.concurrent(Task.run, .{&task}) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return error.SkipZigTest,
        };
        // Readiness, rather than a sleep, puts stopping and wake after the
        // task has entered its poll loop; a task that never starts fails the
        // test by name at the bound a wait has (`wait.Bounds`).
        const began: std.Io.Timestamp = .now(std.testing.io, .awake);
        while (!task.entered.load(.acquire)) {
            if (began.durationTo(.now(std.testing.io, .awake)).toMilliseconds() > (wait.Bounds{}).wait) {
                // A task that never started is taken back unstarted.
                future.cancel(std.testing.io) catch {};
                return error.TaskNeverEntered;
            }
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        task.stopping.store(true, .release);
        f.watcher.wake();
        try future.await(std.testing.io);
        try std.testing.expect(task.polls >= 1);
    }
}

test "a watcher says what it is watching" {
    const io = std.testing.io;
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        const gpa = std.testing.allocator;

        const later = try f.path("later");
        defer gpa.free(later);
        const here = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });
        const waiting = try wait.add(&f.watcher, f.io, later, .{ .pending = true });

        const held = try f.watcher.watches(gpa);
        defer gpa.free(held);
        try expect.equal(@as(usize, 2), held.len);
        try expect.equal(here, held[0].id);
        try std.testing.expectEqualStrings(f.root, held[0].path);
        try std.testing.expect(held[0].recursive);
        try std.testing.expect(!held[0].waiting);
        try expect.equal(waiting, held[1].id);
        try std.testing.expectEqualStrings(later, held[1].path);
        // Parked on an ancestor is still not watching what was asked
        // for, and a program diffing what it meant to watch against
        // what it has needs to be told which.
        try std.testing.expect(held[1].waiting);

        f.watcher.remove(io, waiting);
        const after = try f.watcher.watches(gpa);
        defer gpa.free(after);
        try expect.equal(@as(usize, 1), after.len);
    }
}

test "the descriptor becomes readable when there is something to report" {
    // No backend has a descriptor there, and `std.posix.poll` is not a call
    // Windows has.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;

    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        const descriptor = f.watcher.fd() orelse continue;
        // In a directory of the test's own: inotify says what is removed
        // beside a watched directory, and beside the fixture's that is what
        // the other tests remove, whenever they end.
        try f.tmp.dir.createDir(f.io, "watched", .default_dir);
        const watched = try f.path("watched");
        defer std.testing.allocator.free(watched);
        _ = try wait.add(&f.watcher, f.io, watched, .{});
        try f.settle();

        try f.write("watched/a.txt", "one");

        // This is the whole promise: a program with a wait loop of its
        // own waits on this and calls `poll` when it fires. The suite
        // used to assert only that it was not null.
        //
        // Readable means there is something to read, not that `poll`
        // will certainly return an event -- a delivery can resolve to
        // nothing once it is looked at -- so the assertion is one way
        // round only.
        var fds: [1]std.posix.pollfd = .{.{
            .fd = descriptor,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        // No timeout: the descriptor becomes readable with the write, however late.
        try std.testing.expect(try std.posix.poll(&fds, -1) > 0);
        try f.expectEvent("watched/a.txt", .created);

        // And the other half of the promise: a wait loop that fires
        // when nothing has happened would spin. A `poll` that came
        // back empty has taken everything the descriptor held, so
        // right after one the descriptor is quiet.
        try f.settle();
        fds[0].revents = 0;
        try expect.equal(@as(usize, 0), try std.posix.poll(&fds, 0));
        // A tree nobody touches has nothing to report, though the system
        // may still deliver late what resolves to nothing -- FSEvents
        // does. Each such wake drains to no event and leaves the
        // descriptor quiet again; a loop that fired forever would not.
        var wakes: usize = 0;
        while (true) : (wakes += 1) {
            fds[0].revents = 0;
            if (try std.posix.poll(&fds, 500) == 0) break;
            try std.testing.expect(wakes < 3);
            try expect.equal(@as(usize, 0), (try f.watcher.poll(f.io, ms(0))).len);
            fds[0].revents = 0;
            try expect.equal(@as(usize, 0), try std.posix.poll(&fds, 0));
        }
    }
}

test "two watchers in one process do not disturb each other" {
    for (backends) |backend| {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        try tmp.dir.createDirPath(io, "one");
        try tmp.dir.createDirPath(io, "two");

        const first_root = try std.Io.Dir.path.join(gpa, &.{ root, "one" });
        defer gpa.free(first_root);
        const second_root = try std.Io.Dir.path.join(gpa, &.{ root, "two" });
        defer gpa.free(second_root);

        var first: Watcher = try .init(gpa, std.testing.io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer first.deinit(io);
        var second: Watcher = try .init(gpa, std.testing.io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer second.deinit(io);
        _ = try wait.add(&first, io, first_root, .{});
        _ = try wait.add(&second, io, second_root, .{});

        try tmp.dir.writeFile(io, .{ .sub_path = "one/a.txt", .data = "one" });
        try tmp.dir.writeFile(io, .{ .sub_path = "two/b.txt", .data = "two" });

        const wanted_first = try std.Io.Dir.path.join(gpa, &.{ first_root, "a.txt" });
        defer gpa.free(wanted_first);
        const wanted_second = try std.Io.Dir.path.join(gpa, &.{ second_root, "b.txt" });
        defer gpa.free(wanted_second);

        var saw_first = false;
        var saw_second = false;
        var pace: wait.Pace = try .start(&first);
        defer pace.end();
        while (try pace.until(saw_first and saw_second)) {
            for (try pace.poll(io, ms(100))) |event| {
                try std.testing.expect(!std.mem.eql(u8, event.path, wanted_second));
                if (std.mem.eql(u8, event.path, wanted_first)) saw_first = true;
            }
            for (try second.poll(io, ms(100))) |event| {
                try std.testing.expect(!std.mem.eql(u8, event.path, wanted_first));
                if (std.mem.eql(u8, event.path, wanted_second)) saw_second = true;
            }
        }
        if (!(saw_first and saw_second)) return wait.missed(&first);
        try std.testing.expect(saw_first);
        try std.testing.expect(saw_second);
    }
}

/// The number the next descriptor opened would have, on a system that gives
/// out the lowest free one. Zero on Windows, whose handles say nothing.
fn nextDescriptor(io: std.Io) !usize {
    if (builtin.target.os.tag == .windows) return 0;
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    return @intCast(dir.handle);
}

test "a watcher there is no memory for gives back all it had taken, its history asked for or not" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Enough that a descriptor kept by each is not taken for one that
    // something else in this process opened meanwhile.
    const rounds = 64;
    for (backends) |backend| for ([_]?usize{ null, 8 }) |history| {
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            const before = try nextDescriptor(io);
            var made = false;
            for (0..rounds) |_| {
                var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
                if (Watcher.init(failing.allocator(), io, .{ .backend = backend, .history = history })) |value| {
                    var watcher = value;
                    watcher.deinit(io);
                    made = true;
                } else |err| try expect.equal(error.OutOfMemory, err);
                try expect.equal(failing.allocated_bytes, failing.freed_bytes);
            }
            try std.testing.expect(try nextDescriptor(io) < before + rounds);
            if (made) break;
        }
        if (history != null) try std.testing.expect(fail_index > 0);
    };
}

test "a watch removed after a poll that failed has no event in the next" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try Fixture.init(.poll);
    defer f.deinit();
    try f.tmp.dir.createDirPath(io, "gone");
    try f.tmp.dir.createDirPath(io, "kept");
    const gone_root = try f.path("gone");
    defer gpa.free(gone_root);
    const kept_root = try f.path("kept");
    defer gpa.free(kept_root);
    const gone = try f.watcher.add(io, gone_root, .{});
    const kept = try f.watcher.add(io, kept_root, .{});

    // Returned, and so the caller's until the next `poll`.
    try f.watcher.batch.push(gpa, io, gone, gone_root, .attributes, .directory);
    const held = try f.watcher.poll(io, ms(0));
    try expect.equal(@as(usize, 1), held.len);

    const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .checkCancel, .n = 1 } },
        .fault = .cancel,
        .times = 0,
    }} });
    defer fio.deinit();
    try expect.failure(error.Canceled, f.watcher.poll(fio.io(), ms(0)));
    // What such a `poll` has gathered by then: a change of each, and one
    // `debounce` holds back.
    try f.watcher.batch.push(gpa, io, gone, gone_root, .attributes, .directory);
    try f.watcher.batch.push(gpa, io, kept, kept_root, .attributes, .directory);
    try f.watcher.batch.deferChange(gpa, io, gone, gone_root, .overflow, null, .directory);
    f.watcher.remove(io, gone);

    const events = try f.watcher.poll(io, ms(0));
    try expect.equal(@as(usize, 1), events.len);
    try expect.equal(kept, events[0].id);
    try expect.equalSlices(u8, kept_root, events[0].path);

    // One that was returned outlives its watch, until the next `poll`.
    f.watcher.remove(io, kept);
    try expect.equalSlices(u8, kept_root, events[0].path);
    try expect.equal(@as(usize, 0), (try f.watcher.poll(io, ms(0))).len);
}

test "a watch can be removed from inside a poll loop" {
    const io = std.testing.io;
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "one");
        try f.tmp.dir.createDirPath(std.testing.io, "two");

        const gpa = std.testing.allocator;
        const first_root = try f.path("one");
        defer gpa.free(first_root);
        const second_root = try f.path("two");
        defer gpa.free(second_root);

        const first = try wait.add(&f.watcher, f.io, first_root, .{});
        _ = try wait.add(&f.watcher, f.io, second_root, .{});
        try f.settle();

        try f.write("one/a.txt", "one");
        try f.write("two/b.txt", "two");

        // Removing a watch while its events are in the caller's hands is
        // documented as supported, and is what a program that reacts to
        // an event by dropping the watch does.
        var removed = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(removed)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                if (event.id == first) {
                    f.watcher.remove(io, first);
                    removed = true;
                }
            }
        }
        try wait.seen(&f.watcher, removed);
        try expect.equal(@as(usize, 1), f.watcher.stats().watches);

        // The other watch still works.
        try f.write("two/c.txt", "three");
        try f.expectEvent("two/c.txt", .created);
    }
}

test "a watcher offers checkpoints exactly where it can resume" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try seeded(&f.watcher, f.io);
        var saved = try f.watcher.checkpoint(std.testing.allocator);
        defer if (saved) |*checkpoint| checkpoint.deinit();
        try expect.equal(lookout.tracksCheckpoint(backend), saved != null);
    }
}

test "what changed while nothing was watching is reported on resuming" {
    if (!lookout.tracksCheckpoint(lookout.default_backend)) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "kept.txt", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "gone.txt", .data = "one" });

    // Set once the watcher gave one: a failure before then frees nothing.
    var token: ?[]u8 = null;
    defer if (token) |t| gpa.free(t);
    {
        var watcher: Watcher = try .init(gpa, std.testing.io, .{});
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{ .recursive = true });
        try wait.drain(&watcher, io);
        try seeded(&watcher, io);
        var where = (try watcher.checkpoint(gpa)).?;
        defer where.deinit();
        token = try where.token(gpa);
    }

    // Nothing is watching now, which is exactly when the interesting
    // changes happen to a tool that was not running.
    try tmp.dir.writeFile(io, .{ .sub_path = "while-away.txt", .data = "two" });
    try tmp.dir.writeFile(io, .{ .sub_path = "kept.txt", .data = "one and two" });
    try tmp.dir.deleteFile(io, "gone.txt");

    var checkpoint = try lookout.Checkpoint.parse(gpa, token.?);
    defer checkpoint.deinit();
    var watcher: Watcher = try .init(gpa, std.testing.io, .{ .checkpoint = checkpoint });
    defer watcher.deinit(io);
    _ = try wait.add(&watcher, io, root, .{ .recursive = true });

    const appeared = try std.Io.Dir.path.join(gpa, &.{ root, "while-away.txt" });
    defer gpa.free(appeared);
    const changed = try std.Io.Dir.path.join(gpa, &.{ root, "kept.txt" });
    defer gpa.free(changed);
    const deleted = try std.Io.Dir.path.join(gpa, &.{ root, "gone.txt" });
    defer gpa.free(deleted);

    var saw_appeared = false;
    var saw_changed = false;
    var saw_deleted = false;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(saw_appeared and saw_changed and saw_deleted)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (std.mem.eql(u8, event.path, appeared)) saw_appeared = true;
            if (std.mem.eql(u8, event.path, changed)) saw_changed = true;
            if (std.mem.eql(u8, event.path, deleted) and event.kind == .removed) saw_deleted = true;
        }
    }
    if (!(saw_appeared and saw_changed and saw_deleted)) return wait.missed(&watcher);
    try std.testing.expect(saw_appeared);
    try std.testing.expect(saw_changed);
    // A path that was there at the position and is not there now is the
    // half a watcher that only looks forward cannot report.
    try std.testing.expect(saw_deleted);
}

test "an include list reports what it names and nothing else" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "src/deep");

        _ = try wait.add(&f.watcher, f.io, f.root, .{
            .recursive = true,
            .filter = .{ .only = &.{"src/**/*.zig"} },
        });
        try f.settle();

        const gpa = std.testing.allocator;
        const unwanted = try f.path("src/notes.txt");
        defer gpa.free(unwanted);
        const wanted = try f.path("src/deep/main.zig");
        defer gpa.free(wanted);

        try f.write("src/notes.txt", "one");
        try f.write("notes.zig", "two");
        try f.write("src/deep/main.zig", "three");

        // The walk still reached the directory the file is in, which is
        // the half an include list gets wrong if it prunes what it does
        // not name.
        var found = false;
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(f.io, ms(200))) |event| {
                try std.testing.expect(!std.mem.eql(u8, event.path, unwanted));
                if (std.mem.eql(u8, event.path, wanted)) found = true;
            }
        }
        try wait.seen(&f.watcher, found);
    }
}

test "resuming retains a debounced change that poll has not handed out" {
    if (comptime !lookout.supported(.fsevents)) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const wanted = try std.Io.Dir.path.join(gpa, &.{ root, "held.txt" });
    defer gpa.free(wanted);
    // Set once the watcher gave one: a failure before then releases nothing.
    var saved: ?lookout.Checkpoint = null;
    defer if (saved) |*s| s.deinit();
    {
        var watcher = try Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents, .debounce = .fromMilliseconds(200), .latency = .fromMilliseconds(0) });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{});
        try tmp.dir.writeFile(io, .{ .sub_path = "held.txt", .data = "one" });
        // Read the backend without promoting: stage the pending delivery
        // deterministically, independent of a pause in the test thread.
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(watcher.batch.held.count() != 0)) {
            try watcher.impl.fsevents.wait(io, &watcher.batch, &watcher.wakeup, timing.within(0));
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        try std.testing.expect(watcher.batch.held.count() != 0);
        try seeded(&watcher, io);
        saved = (try watcher.checkpoint(gpa)).?;
    }
    var resumed = try Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = saved.?, .latency = .fromMilliseconds(0) });
    defer resumed.deinit(io);
    _ = try wait.add(&resumed, io, root, .{});
    var saw = false;
    var pace: wait.Pace = try .start(&resumed);
    defer pace.end();
    while (try pace.until(saw)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (std.mem.eql(u8, event.path, wanted)) saw = true;
        }
    }
    if (!saw) std.debug.print("resume skipped unhanded path={s} checkpoint={any}\n", .{ wanted, saved.?.state.value });
    try std.testing.expect(saw);
}

test "checkpoints keep settling and rename changes beside handed deliveries" {
    if (comptime !lookout.supported(.fsevents)) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]lookout.Watcher.Options{ .{ .settle = .fromMilliseconds(200) }, .{ .debounce = .fromMilliseconds(200) } }) |holding| {
        var f = try Fixture.initOptions(.{
            .backend = .fsevents,
            .latency = .fromMilliseconds(0),
            .settle = holding.settle,
            .debounce = holding.debounce,
        });
        defer f.deinit();
        try f.write("held.txt", "one");
        try f.write("from.txt", "one");
        const id = try wait.add(&f.watcher, f.io, f.root, .{});
        try f.settle();
        const held = try f.path("held.txt");
        defer gpa.free(held);
        const from = try f.path("from.txt");
        defer gpa.free(from);
        const to = try f.path("to.txt");
        defer gpa.free(to);
        const handed = try f.path("handed.txt");
        defer gpa.free(handed);

        try f.watcher.batch.deferChange(gpa, f.io, id, handed, .overflow, null, .file);
        const delivered = try f.watcher.poll(f.io, ms(0));
        try expect.equal(@as(usize, 1), delivered.len);
        // The next changes are unhanded even though a prior delivery
        // remains borrowed by the caller. Staging avoids clock races.
        try f.watcher.batch.push(gpa, io, id, held, .modified, .file);
        if (holding.debounce.nanoseconds != 0) {
            try f.watcher.batch.pushRename(gpa, io, id, to, from, .file);
        } else {
            const stream = f.watcher.impl.fsevents.streams.get(id).?;
            stream.pairing.held = .{
                .id = id,
                .path = try gpa.dupe(u8, from),
                .flags = records.flag.item_renamed,
                .event = stream.cursor,
            };
        }
        try seeded(&f.watcher, f.io);
        var checkpoint = (try f.watcher.checkpoint(gpa)).?;
        defer checkpoint.deinit();
        const text = try checkpoint.token(gpa);
        defer gpa.free(text);
        var parsed = try lookout.Checkpoint.parse(gpa, text);
        defer parsed.deinit();
        // Changing holding options must not lose the pending changes.
        var resumed = try Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = parsed, .latency = .fromMilliseconds(0) });
        defer resumed.deinit(io);
        const restored = try wait.add(&resumed, io, f.root, .{});
        if (holding.settle.nanoseconds != 0) {
            try std.testing.expectEqualStrings(from, resumed.impl.fsevents.streams.get(restored).?.pairing.held.?.path);
            try resumed.impl.fsevents.wait(io, &resumed.batch, &resumed.wakeup, timing.within(0));
        }
        const events = try resumed.poll(io, ms(0));
        var saw_modified = false;
        var saw_rename = false;
        for (events) |event| {
            try std.testing.expect(event.id == restored);
            try std.testing.expect(!std.mem.eql(u8, event.path, handed));
            if (std.mem.eql(u8, event.path, held) and event.kind == .modified) saw_modified = true;
            if (std.mem.eql(u8, event.path, to) and event.kind == .renamed) {
                try std.testing.expectEqualStrings(from, event.from.?);
                saw_rename = true;
            }
        }
        try std.testing.expect(saw_modified);
        if (holding.debounce.nanoseconds != 0) {
            try std.testing.expect(saw_rename);
        } else {
            // A raw half, unlike a completed rename, is restored to the
            // pairing owner before waiting for any new native delivery.
            // poll(0) resolves it; its path remains known on this tree.
            try std.testing.expect(resumed.impl.fsevents.streams.get(restored).?.pairing.held == null);
        }
    }
}

test "a crash before checkpoint persistence replays the uncommitted delivery" {
    const io = std.testing.io;
    if (comptime !lookout.supported(.fsevents)) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var f = try Fixture.initOptions(.{ .backend = .fsevents, .latency = .fromMilliseconds(0) });
    defer f.deinit();
    _ = try wait.add(&f.watcher, f.io, f.root, .{});
    try f.settle();
    try seeded(&f.watcher, f.io);
    var before = (try f.watcher.checkpoint(gpa)).?;
    defer before.deinit();
    try f.write("delivered.txt", "one");
    try f.expectEvent("delivered.txt", .created);
    // The write can reach the stream as more than one record (the creation,
    // then its content): the checkpoint is taken once all of it is delivered,
    // as a program takes it after handling what it was given.
    try f.settle();
    try seeded(&f.watcher, f.io);
    var after = (try f.watcher.checkpoint(gpa)).?;
    defer after.deinit();
    const wanted = try f.path("delivered.txt");
    defer gpa.free(wanted);
    // The saved checkpoint is the commit boundary. Choosing the previous
    // one models a crash after delivery but before processing/persistence.
    for ([_]lookout.Checkpoint{ before, after }, [_]bool{ true, false }) |saved, should_replay| {
        var resumed = try Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = saved, .latency = .fromMilliseconds(0) });
        defer resumed.deinit(io);
        _ = try wait.add(&resumed, io, f.root, .{});
        var saw = false;
        // A replay that must come is waited for; one that must not is watched for.
        var pace: wait.Pace = try .start(&resumed);
        defer pace.end();
        while (try if (should_replay) pace.until(saw) else pace.running()) {
            for (try pace.poll(io, ms(200))) |event| {
                if (std.mem.eql(u8, event.path, wanted)) saw = true;
            }
        }
        if (saw != should_replay) std.debug.print("checkpoint crash replay wanted={} saw={} path={s}\n", .{ should_replay, saw, wanted });
        try expect.equal(should_replay, saw);
    }
}

test "checkpoint allocation failures leave the delivery and snapshot owned" {
    const io = std.testing.io;
    if (comptime !lookout.supported(.fsevents)) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var f = try Fixture.init(.fsevents);
    defer f.deinit();
    const id = try wait.add(&f.watcher, f.io, f.root, .{});
    try seeded(&f.watcher, f.io);
    try f.watcher.batch.deferChange(gpa, f.io, id, f.root, .renamed, f.root, .directory);
    var failures: usize = 0;
    while (true) : (failures += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = failures });
        if (tryCheckpoint(failing.allocator(), &f.watcher)) |*snapshot| {
            var saved = snapshot.*;
            saved.deinit();
            break;
        } else |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(@as(usize, 1), f.watcher.batch.deferred.items.len);
            try std.testing.expectEqualStrings(f.root, f.watcher.batch.deferred.items[0].from.?);
            try expect.equal(failing.allocated_bytes, failing.freed_bytes);
        }
    }
    try std.testing.expect(failures > 0);
    try seeded(&f.watcher, f.io);
    var saved = (try f.watcher.checkpoint(gpa)).?;
    defer saved.deinit();
    // init copies all resume state. Sweeping its allocator also checks
    // descriptors and dispatch queues are released after clone failures.
    failures = 0;
    while (true) : (failures += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = failures });
        if (Watcher.init(failing.allocator(), std.testing.io, .{ .backend = .fsevents, .checkpoint = saved })) |value| {
            var watcher = value;
            watcher.deinit(io);
            break;
        } else |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(failing.allocated_bytes, failing.freed_bytes);
        }
    }
    try std.testing.expect(failures > 0);
}

fn tryCheckpoint(gpa: std.mem.Allocator, watcher: *const Watcher) !lookout.Checkpoint {
    return (try watcher.checkpoint(gpa)).?;
}

test "checkpoint restoration rolls back a failed add and preserves prior slices" {
    if (comptime !lookout.supported(.fsevents)) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var f = try Fixture.init(.fsevents);
    defer f.deinit();
    try f.tmp.dir.createDirPath(io, "later");
    const later = try f.path("later");
    defer gpa.free(later);
    const id = try wait.add(&f.watcher, f.io, later, .{});
    const moved_to = try f.path("later/new");
    defer gpa.free(moved_to);
    const moved_from = try f.path("later/old");
    defer gpa.free(moved_from);
    try f.watcher.batch.deferChange(gpa, f.io, id, moved_to, .renamed, moved_from, .file);
    try seeded(&f.watcher, f.io);
    var saved = (try f.watcher.checkpoint(gpa)).?;
    defer saved.deinit();
    var failures: usize = 0;
    while (true) : (failures += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{});
        var succeeded = false;
        {
            var resumed = try Watcher.init(failing.allocator(), std.testing.io, .{ .backend = .fsevents, .checkpoint = saved, .latency = .fromMilliseconds(0) });
            defer resumed.deinit(io);
            const prior_id = try wait.add(&resumed, io, f.root, .{});
            try resumed.batch.deferChange(failing.allocator(), f.io, prior_id, f.root, .overflow, null, .directory);
            const prior = try resumed.poll(io, ms(0));
            try expect.equal(@as(usize, 1), prior.len);
            const borrowed = prior.ptr;
            const borrowed_path = prior[0].path.ptr;
            failing.fail_index = failing.alloc_index + failures;
            const answer = wait.add(&resumed, io, later, .{});
            failing.fail_index = std.math.maxInt(usize);
            try expect.equal(borrowed, resumed.batch.events.items.ptr);
            try expect.equal(borrowed_path, prior[0].path.ptr);
            try std.testing.expectEqualStrings(f.root, prior[0].path);
            if (answer) |_| {
                var saw = false;
                for (try resumed.poll(io, ms(0))) |event| {
                    if (std.mem.eql(u8, event.path, moved_to) and event.kind == .renamed) {
                        try std.testing.expectEqualStrings(moved_from, event.from.?);
                        saw = true;
                    }
                }
                try std.testing.expect(saw);
                succeeded = true;
            } else |err| {
                try expect.equal(error.OutOfMemory, err);
                try expect.equal(@as(usize, 1), resumed.stats().watches);
                try expect.equal(@as(usize, 0), resumed.batch.deferred.items.len);
                _ = try wait.add(&resumed, io, later, .{});
                try expect.equal(@as(usize, 1), resumed.batch.deferred.items.len);
            }
        }
        try expect.equal(failing.allocated_bytes, failing.freed_bytes);
        if (succeeded) break;
    }
    try std.testing.expect(failures > 0);
}

test "the watches are listed in the order they were added, after a removal too" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var f = try Fixture.init(.poll);
    defer f.deinit();
    var ids: [4]lookout.WatchId = undefined;
    var paths: [4][]u8 = undefined;
    for (&ids, &paths, 0..) |*id, *slot, i| {
        const name = [_]u8{'a' + @as(u8, @intCast(i))};
        try f.tmp.dir.createDirPath(std.testing.io, &name);
        slot.* = try f.path(&name);
        id.* = try wait.add(&f.watcher, f.io, slot.*, .{});
    }
    defer for (paths) |p| gpa.free(p);
    f.watcher.remove(io, ids[0]);
    const held = try f.watcher.watches(gpa);
    defer gpa.free(held);
    try expect.equal(@as(usize, 3), held.len);
    for (held, ids[1..], paths[1..]) |info, id, p| {
        try expect.equal(id, info.id);
        try std.testing.expectEqualStrings(p, info.path);
    }
}

/// What a watcher told of each path, in the order it told it.
const Told = struct {
    paths: std.array_hash_map.String(std.ArrayList(Kind)) = .empty,

    fn deinit(t: *Told) void {
        const gpa = std.testing.allocator;
        for (t.paths.keys(), t.paths.values()) |path, *kinds| {
            gpa.free(path);
            kinds.deinit(gpa);
        }
        t.paths.deinit(gpa);
    }

    fn take(t: *Told, events: []const lookout.Event) !void {
        const gpa = std.testing.allocator;
        for (events) |event| {
            if (t.paths.getPtr(event.path)) |kinds| {
                try kinds.append(gpa, event.kind);
                continue;
            }
            const path = try gpa.dupe(u8, event.path);
            errdefer gpa.free(path);
            var kinds: std.ArrayList(Kind) = .empty;
            errdefer kinds.deinit(gpa);
            try kinds.append(gpa, event.kind);
            try t.paths.put(gpa, path, kinds);
        }
    }

    /// Everything until the system is past what was done before.
    fn all(f: *Fixture) !Told {
        var t: Told = .{};
        errdefer t.deinit();
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.running()) try t.take(try pace.poll(f.io, ms(200)));
        return t;
    }

    /// That `sub_path` was told as existing, first and once. FSEvents may add
    /// that a file written just before the watch was written, and nothing
    /// else.
    fn expectExisting(t: *const Told, f: *Fixture, sub_path: []const u8) !void {
        const kinds = try t.of(f, sub_path);
        try std.testing.expect(kinds.len != 0);
        try expect.equal(Kind.existing, kinds[0]);
        for (kinds[1..]) |kind| try std.testing.expect(f.watcher.backend() == .fsevents and (kind == .modified or kind == .attributes));
    }

    fn of(t: *const Told, f: *Fixture, sub_path: []const u8) ![]const Kind {
        const path = if (sub_path.len == 0) try std.testing.allocator.dupe(u8, f.root) else try f.path(sub_path);
        defer std.testing.allocator.free(path);
        return if (t.paths.get(path)) |kinds| kinds.items else &.{};
    }
};

test "a watch that asks is told what is there, once each, a directory before what is in it" {
    for (backends) |backend| for ([_]bool{ true, false }) |recursive| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("a.txt", "one");
        try f.tmp.dir.createDirPath(std.testing.io, "sub/inner");
        try f.write("sub/deep.txt", "two");
        try f.write("left.log", "three");
        try f.settle();

        _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = recursive, .existing = true, .filter = .{ .ignore = &.{"*.log"} } });
        var told = try Told.all(&f);
        defer told.deinit();

        const wants = [_]struct { []const u8, bool }{ .{ "", true }, .{ "a.txt", true }, .{ "sub", true }, .{ "sub/inner", recursive }, .{ "sub/deep.txt", recursive }, .{ "left.log", false } };
        var expected: usize = 0;
        for (wants) |want| {
            if (want[1]) try told.expectExisting(&f, want[0]) else try expect.equal(@as(usize, 0), (try told.of(&f, want[0])).len);
            expected += @intFromBool(want[1]);
        }
        try expect.equal(expected, told.paths.count());
        try std.testing.expectEqualStrings(f.root, told.paths.keys()[0]);
        if (recursive) {
            const sub = try f.path("sub");
            defer std.testing.allocator.free(sub);
            const deep = try f.path("sub/deep.txt");
            defer std.testing.allocator.free(deep);
            try std.testing.expect(told.paths.getIndex(sub).? < told.paths.getIndex(deep).?);
        }
    };
}

test "nothing done between the list and the first poll is left out" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("kept.txt", "one");
        try f.write("gone.txt", "one");
        try f.write("written.txt", "one");
        try f.tmp.dir.createDirPath(std.testing.io, "sub");
        try f.write("sub/gone.txt", "one");
        try f.settle();

        _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true, .existing = true });
        try f.tmp.dir.deleteFile(std.testing.io, "gone.txt");
        try f.tmp.dir.deleteFile(std.testing.io, "sub/gone.txt");
        try f.write("written.txt", "one and two");
        try f.write("made.txt", "one");
        var told = try Told.all(&f);
        defer told.deinit();

        try told.expectExisting(&f, "kept.txt");
        // The last word on each is what is so: told first or not.
        for ([_][]const u8{ "gone.txt", "sub/gone.txt" }) |name| {
            const kinds = try told.of(&f, name);
            try std.testing.expect(kinds.len != 0);
            try expect.equal(Kind.removed, kinds[kinds.len - 1]);
        }
        const written = try told.of(&f, "written.txt");
        try std.testing.expect(written.len != 0);
        try expect.equal(Kind.existing, written[0]);
        const made = try told.of(&f, "made.txt");
        try std.testing.expect(made.len != 0);
        try expect.equal(Kind.created, made[0]);
    }
}

test "a list longer than one poll holds comes whole, with no overflow, held back by nothing" {
    for (backends) |backend| {
        var f = try Fixture.initOptions(.{ .backend = backend, .poll_interval = .fromMilliseconds(20), .max_events = 4, .debounce = .fromMilliseconds(20) });
        defer f.deinit();
        for (0..10) |i| {
            var name: [8]u8 = undefined;
            try f.write(try std.mem.print(&name, "f{d}", .{i}), "x");
        }
        try f.settle();
        _ = try wait.add(&f.watcher, f.io, f.root, .{ .existing = true });

        var told: Told = .{};
        defer told.deinit();
        // Eleven paths, four to a poll that does not wait.
        for ([_]usize{ 4, 4, 3 }) |count| {
            const events = try f.watcher.poll(f.io, ms(0));
            try expect.equal(count, events.len);
            try told.take(events);
        }
        try expect.equal(@as(usize, 11), told.paths.count());
        for (told.paths.values()) |kinds| try std.testing.expectEqualSlices(Kind, &.{.existing}, kinds.items);
        try expect.equal(@as(u64, 0), f.watcher.stats().overflows);
    }
}

test "a watch on a file is told of it, and one waiting for its path of what it finds as made" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.write("a.txt", "one");
        try f.settle();
        const file = try f.path("a.txt");
        defer std.testing.allocator.free(file);
        const later = try f.path("later");
        defer std.testing.allocator.free(later);
        _ = try wait.add(&f.watcher, f.io, file, .{ .existing = true });
        _ = try wait.add(&f.watcher, f.io, later, .{ .existing = true, .pending = true });
        try f.expectEvent("a.txt", .existing);
        try f.write("later", "one");
        try f.expectEvent("later", .created);
    }
}

test "what a followed link leads to is part of the list, spelled under the link" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "watched");
        try f.tmp.dir.createDirPath(std.testing.io, "outside");
        try f.write("outside/deep.txt", "one");
        try f.tmp.dir.symLink(std.testing.io, "../outside", "watched/link", .{ .is_directory = true });
        try f.settle();
        const root = try f.path("watched");
        defer std.testing.allocator.free(root);
        _ = try wait.add(&f.watcher, f.io, root, .{ .recursive = true, .follow_symlinks = true, .existing = true });
        var told = try Told.all(&f);
        defer told.deinit();
        for ([_][]const u8{ "watched", "watched/link", "watched/link/deep.txt" }) |name|
            try told.expectExisting(&f, name);
        try expect.equal(@as(usize, 3), told.paths.count());
    }
}

test "an add that runs out of memory tells nothing of what it had listed" {
    for (backends) |backend| {
        const gpa = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "sub");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/deep.txt", .data = "x" });
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
        defer gpa.free(root);
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var failing = std.testing.FailingAllocator.init(gpa, .{});
            var watcher: Watcher = try .init(failing.allocator(), std.testing.io, .{ .backend = backend });
            defer watcher.deinit(std.testing.io);
            failing.fail_index = failing.alloc_index + fail_index;
            const answer = watcher.add(std.testing.io, root, .{ .recursive = true, .existing = true });
            failing.fail_index = std.math.maxInt(usize);
            if (answer) |_| {
                try expect.equal(@as(usize, 3), watcher.batch.deferred.items.len);
                if (!failing.has_induced_failure) break;
            } else |err| {
                try expect.equal(error.OutOfMemory, err);
                try expect.equal(@as(usize, 0), watcher.batch.deferred.items.len);
            }
        }
    }
}

test "only the chosen kinds are told, of a file made, written and removed" {
    const chosen = [_]lookout.Kinds{
        .{ .created = false, .removed = false, .renamed = false, .attributes = false },
        .{ .modified = false, .removed = false, .renamed = false, .attributes = false },
        .{ .created = false, .modified = false, .renamed = false, .attributes = false },
    };
    for (backends) |backend| for (chosen) |kinds| {
        var f = try Fixture.initOptions(.{ .backend = backend, .poll_interval = .fromMilliseconds(20), .kinds = kinds });
        defer f.deinit();
        try f.write("a.txt", "one");
        _ = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true });
        try f.settle();

        try f.write("made.txt", "one");
        try f.write("a.txt", "one and two");
        var told = try Told.all(&f);
        defer told.deinit();
        try f.tmp.dir.deleteFile(std.testing.io, "a.txt");
        var after = try Told.all(&f);
        defer after.deinit();
        for ([_]*const Told{ &told, &after }) |t| {
            for (t.paths.values()) |seen| for (seen.items) |kind| try std.testing.expect(kinds.has(kind));
        }
        if (kinds.created) try std.testing.expect((try told.of(&f, "made.txt")).len != 0);
        if (kinds.modified) try std.testing.expect((try told.of(&f, "a.txt")).len != 0);
        if (kinds.removed) try std.testing.expect((try after.of(&f, "a.txt")).len != 0);
    };
}

test "a watched path that goes ends its watch out loud, whatever was chosen" {
    for (backends) |backend| {
        var f = try Fixture.initOptions(.{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .kinds = .{ .created = false, .removed = false, .renamed = false, .attributes = false },
        });
        defer f.deinit();
        try f.write("a.txt", "one");
        const file = try f.path("a.txt");
        defer std.testing.allocator.free(file);
        _ = try wait.add(&f.watcher, f.io, file, .{});
        try f.settle();
        try f.tmp.dir.deleteFile(std.testing.io, "a.txt");
        try f.expectEvent("a.txt", .removed);
    }
}

test "a depth tells what is within it, a directory at it among them, and moves with a refilter" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(std.testing.io, "a/b");
        try f.write("a/b/deep.txt", "one");
        const id = try wait.add(&f.watcher, f.io, f.root, .{ .recursive = true, .existing = true, .filter = .{ .max_depth = 2 } });
        var there = try Told.all(&f);
        defer there.deinit();
        for ([_][]const u8{ "", "a", "a/b" }) |sub_path| try there.expectExisting(&f, sub_path);
        try expect.equal(@as(usize, 0), (try there.of(&f, "a/b/deep.txt")).len);

        // A directory made at the depth is told, and what is in it is not.
        try f.tmp.dir.createDirPath(std.testing.io, "a/made/in");
        try f.write("a/b/deep.txt", "one and two");
        try f.write("a/near.txt", "one");
        var told = try Told.all(&f);
        defer told.deinit();
        try expect.equal(Kind.created, (try told.of(&f, "a/made"))[0]);
        try std.testing.expect((try told.of(&f, "a/near.txt")).len != 0);
        for ([_][]const u8{ "a/made/in", "a/b/deep.txt" }) |sub_path|
            try expect.equal(@as(usize, 0), (try told.of(&f, sub_path)).len);

        try f.watcher.refilter(f.io, id, .{ .max_depth = 3 });
        try f.settle();
        try f.write("a/b/deep.txt", "one and two and three");
        var deeper = try Told.all(&f);
        defer deeper.deinit();
        try std.testing.expect((try deeper.of(&f, "a/b/deep.txt")).len != 0);

        try f.watcher.refilter(f.io, id, .{ .max_depth = 1 });
        try f.settle();
        try f.write("a/b/deep.txt", "one");
        try f.write("a/near.txt", "one and two");
        try f.write("root.txt", "one");
        var nearer = try Told.all(&f);
        defer nearer.deinit();
        try std.testing.expect((try nearer.of(&f, "root.txt")).len != 0);
        for ([_][]const u8{ "a/near.txt", "a/b/deep.txt" }) |sub_path|
            try expect.equal(@as(usize, 0), (try nearer.of(&f, sub_path)).len);
    }
}

test "a depth of one costs what a watch that does not recurse does" {
    for (backends) |backend| {
        var held: [2]usize = undefined;
        for ([_]lookout.Watcher.AddOptions{ .{}, .{ .recursive = true, .filter = .{ .max_depth = 1 } } }, &held) |options, *registrations| {
            var f = try Fixture.init(backend);
            defer f.deinit();
            for ([_][]const u8{ "a/b", "c" }) |sub_path| try f.tmp.dir.createDirPath(std.testing.io, sub_path);
            try f.write("file.txt", "one");
            _ = try wait.add(&f.watcher, f.io, f.root, options);
            try f.settle();
            try f.tmp.dir.createDirPath(std.testing.io, "made/in");
            try f.settle();
            registrations.* = f.watcher.stats().registrations;
        }
        try expect.equal(held[0], held[1]);
    }
}

test "a checkpoint resumes only at the depth it was taken with" {
    if (comptime !lookout.supported(.fsevents)) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const options: lookout.Watcher.AddOptions = .{ .recursive = true, .filter = .{ .max_depth = 2 } };
    var saved: ?lookout.Checkpoint = null;
    defer if (saved) |*s| s.deinit();
    {
        var watcher = try Watcher.init(gpa, io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, options);
        try seeded(&watcher, io);
        saved = (try watcher.checkpoint(gpa)).?;
    }
    const token = try saved.?.token(gpa);
    defer gpa.free(token);
    var read = try lookout.Checkpoint.parse(gpa, token);
    defer read.deinit();
    for ([_]?usize{ null, 3 }) |other| {
        var refused = try Watcher.init(gpa, io, .{ .backend = .fsevents, .checkpoint = read });
        defer refused.deinit(io);
        try expect.failure(error.InvalidCheckpoint, refused.add(io, root, .{ .recursive = true, .filter = .{ .max_depth = other } }));
    }
    var resumed = try Watcher.init(gpa, io, .{ .backend = .fsevents, .checkpoint = read });
    defer resumed.deinit(io);
    _ = try resumed.add(io, root, options);
}
