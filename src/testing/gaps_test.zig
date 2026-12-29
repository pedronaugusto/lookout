//! Proving tests, one per defect.
//!
//! Each of these failed before the change it stands for and passes after
//! it. They live apart from `suite_test.zig` because that file is the
//! contract every backend is held to, while these name a particular way
//! one backend, or one shared rule, was wrong.

const std = @import("std");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const wait = @import("timeout.zig");
const builtin = @import("builtin");

const lookout = @import("../lookout.zig");
const ms = @import("timeout.zig").ms;
const identity = @import("../identity.zig");
const records = @import("../backend/fsevents/records.zig");
const Kind = lookout.Kind;
const Watcher = lookout.Watcher;

/// Every backend this target was built with.
const backends: []const lookout.Backend = all: {
    const values = std.enums.values(lookout.Backend);
    var list: [values.len]lookout.Backend = undefined;
    var len: usize = 0;
    for (values) |backend| {
        if (backend == .auto or !lookout.supported(backend)) continue;
        list[len] = backend;
        len += 1;
    }
    const final = list[0..len].*;
    break :all &final;
};

fn writeBurst(dir: std.Io.Dir, count: usize) !void {
    for (0..count) |i| {
        var name: [64]u8 = undefined;
        try dir.writeFile(std.testing.io, .{
            .sub_path = std.mem.print(&name, "burst-entry-{d}.txt", .{i}) catch unreachable,
            .data = "x",
        });
    }
}

/// Polls until nothing has arrived for a whole timeout, counting what did.
const Tally = struct {
    created: usize = 0,
    overflow: usize = 0,
    modified: usize = 0,

    fn count(t: *Tally, events: []const lookout.Event) void {
        for (events) |event| switch (event.kind) {
            .created => t.created += 1,
            .overflow => t.overflow += 1,
            .modified => t.modified += 1,
            else => {},
        };
    }

    fn drain(t: *Tally, io: std.Io, watcher: *Watcher) !void {
        var pace: wait.Pace = try .start(watcher);
        defer pace.end();
        while (try pace.running()) t.count(try pace.poll(io, ms(200)));
    }
};

test "a change inside a renamed directory is not a creation" {
    // The Apple backend remembers every path it has seen, so that an
    // accumulated `ItemCreated` flag can be told from a write. Renaming a
    // directory left every remembered path under the old name, so the
    // first write inside the new name looked like a creation.
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for (backends) |backend| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        try tmp.dir.createDirPath(io, "sub");
        try tmp.dir.writeFile(io, .{ .sub_path = "sub/a.txt", .data = "one" });

        var watcher: Watcher = try .init(gpa, std.testing.io, .{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
        });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{ .recursive = true });
        try wait.drain(&watcher, io);

        const moved = try std.Io.Dir.path.join(gpa, &.{ root, "sub2" });
        defer gpa.free(moved);

        try tmp.dir.rename("sub", tmp.dir, "sub2", io);

        // Waited for rather than slept through: the write below has to
        // happen after the watcher has taken the rename in, or what it
        // reports is a race and not a rule.
        var lost = false;
        var settled = false;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(settled or lost)) {
            for (try pace.poll(io, ms(200))) |event| {
                if (event.kind == .overflow) lost = true;
                if (std.mem.startsWith(u8, event.path, moved)) settled = true;
            }
        }
        try std.testing.expect(settled or lost);
        var drained: wait.Pace = try .start(&watcher);
        defer drained.end();
        while (try drained.running()) {
            for (try drained.poll(io, ms(200))) |event| {
                if (event.kind == .overflow) lost = true;
            }
        }
        // A kernel that lost track of the rename says so, and then what
        // it remembers about the tree is not this test's to assert
        // about: the caller is being told to read the tree again.
        if (lost) continue;

        try tmp.dir.writeFile(io, .{ .sub_path = "sub2/a.txt", .data = "one and two" });

        const wanted = try std.Io.Dir.path.join(gpa, &.{ root, "sub2", "a.txt" });
        defer gpa.free(wanted);

        var saw_created = false;
        var saw_modified = false;
        pace.end();
        pace = try .start(&watcher);
        while (try pace.until(saw_modified or lost)) {
            for (try pace.poll(io, ms(200))) |event| {
                if (event.kind == .overflow) lost = true;
                if (!std.mem.eql(u8, event.path, wanted)) continue;
                if (event.kind == .created) saw_created = true;
                if (event.kind == .modified) saw_modified = true;
            }
        }
        if (lost) continue;
        // FSEvents can deliver the metadata change made by opening and
        // truncating the file before its content-change record. That is
        // not the creation this test guards against, so wait for the
        // content change while remembering whether a creation appeared
        // at any point on the way.
        if (saw_created or !saw_modified) {
            std.debug.print("{s}: created={}, modified={} after a directory rename\n", .{
                @tagName(backend), saw_created, saw_modified,
            });
        }
        try std.testing.expect(!saw_created);
        try wait.seen(&watcher, saw_modified);
    }
}

test "a watch spelled in another case than the disk still reports" {
    // A path that does not exist yet cannot be canonicalised, so the
    // spelling the caller used is the spelling the watch is taken under.
    // On a volume that folds case the operating system then names the
    // same path differently, and a byte-exact comparison drops every
    // event.

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for (backends) |backend| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        var watcher: Watcher = try .init(gpa, std.testing.io, .{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
        });
        defer watcher.deinit(io);

        const facts = identity.read(io, root);
        if (facts.case_sensitive orelse true) continue;
        // Asked for in upper case; created in lower case.
        const asked = try std.Io.Dir.path.join(gpa, &.{ root, "TARGET" });
        defer gpa.free(asked);
        _ = try wait.add(&watcher, io, asked, .{ .pending = true, .recursive = true });

        try tmp.dir.createDirPath(io, "target");

        // Promotion adopts the actual kernel spelling and keeps the request.
        var promoted = false;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(promoted)) {
            for (try pace.poll(io, ms(200))) |event| {
                if (event.kind == .created and std.mem.endsWith(u8, event.path, "target")) promoted = true;
            }
        }
        if (!promoted) std.debug.print("{s}: {s} never appeared\n", .{ @tagName(backend), asked });
        try wait.seen(&watcher, promoted);

        // And the watch on it is a real watch: what happens inside is
        // reported, though the kernel spells the path the other way.
        try tmp.dir.writeFile(io, .{ .sub_path = "target/a.txt", .data = "one" });
        var found = false;
        pace.end();
        pace = try .start(&watcher);
        while (try pace.until(found)) {
            for (try pace.poll(io, ms(200))) |event| {
                if (std.mem.endsWith(u8, event.path, "a.txt")) found = true;
            }
        }
        if (!found) std.debug.print("{s}: nothing under {s}\n", .{ @tagName(backend), asked });
        try wait.seen(&watcher, found);
    }
}

test "explicit case insensitive filtering excludes across filesystem policies" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for (backends) |backend| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        try tmp.dir.createDirPath(io, "skip");

        var watcher: Watcher = try .init(gpa, std.testing.io, .{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
        });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{
            .recursive = true,
            .filter = .{ .ignore = &.{"SKIP"}, .case = .unicode },
        });
        try wait.drain(&watcher, io);

        const ignored = try std.Io.Dir.path.join(gpa, &.{ root, "skip" });
        defer gpa.free(ignored);
        const wanted = try std.Io.Dir.path.join(gpa, &.{ root, "kept.txt" });
        defer gpa.free(wanted);

        try tmp.dir.writeFile(io, .{ .sub_path = "skip/a.txt", .data = "one" });
        try tmp.dir.writeFile(io, .{ .sub_path = "kept.txt", .data = "two" });

        var found = false;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(io, ms(200))) |event| {
                try std.testing.expect(!std.mem.startsWith(u8, event.path, ignored));
                if (std.mem.eql(u8, event.path, wanted)) found = true;
            }
        }
        try wait.seen(&watcher, found);
    }
}

test "a slow write is one event, and it arrives after the writing stops" {
    // `settle_ms` waits for a file to stop changing. The quiet window on
    // its own is a guess -- a kernel that coalesces several writes into
    // one notification can leave it closing over a file that is still
    // growing -- so `Batch.promote` measures the file as well, and the
    // unit test beside it is what proves that. This one holds the whole
    // contract together: one event, and not before the writing is over.
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var watcher: Watcher = try .init(gpa, std.testing.io, .{
        .backend = .poll,
        .poll_interval = .fromMilliseconds(20),
        .settle = .fromMilliseconds(200),
        .latency = .fromMilliseconds(0),
    });
    defer watcher.deinit(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "big.bin", .data = "" });
    _ = try wait.add(&watcher, io, root, .{});
    try wait.drain(&watcher, io);

    const wanted = try std.Io.Dir.path.join(gpa, &.{ root, "big.bin" });
    defer gpa.free(wanted);

    const Writer = struct {
        dir: std.Io.Dir,
        done: std.atomic.Value(bool) = .init(false),

        const Self = @This();

        fn run(self: *Self) void {
            const w_io = std.testing.io;
            const chunk: *const [64 * 1024]u8 = &@splat('x');
            var file = self.dir.createFile(w_io, "big.bin", .{ .truncate = false }) catch return;
            defer file.close(w_io);
            var buffer: [4096]u8 = undefined;
            var out = file.writer(w_io, &buffer);
            for (0..20) |_| {
                out.interface.writeAll(chunk) catch break;
                out.interface.flush() catch break;
                w_io.sleep(.fromMilliseconds(25), .awake) catch break;
            }
            self.done.store(true, .release);
        }
    };
    var writer: Writer = .{ .dir = tmp.dir };
    const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
    defer thread.join();

    // Nothing is reported while the file is still being written to.
    while (!writer.done.load(.acquire)) {
        for (try watcher.poll(io, ms(100))) |event| try std.testing.expect(!std.mem.eql(u8, event.path, wanted));
    }
    // Then once, the writes settled: paced from the last write on.
    var seen: usize = 0;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.past(seen != 0)) {
        for (try pace.poll(io, ms(100))) |event| {
            if (!std.mem.eql(u8, event.path, wanted)) continue;
            try expect.equal(Kind.modified, event.kind);
            seen += 1;
        }
    }
    if (seen == 0) return wait.missed(&watcher);
    try expect.equal(@as(usize, 1), seen);
}

test "one write is one report on the poll backend, or two past the hash cap: never one a scan" {
    // A racy file the backend can hash is compared by content and reported
    // once. Past `Snapshot.content_hash_cap` nothing can be compared: it is
    // reported as written and once more as it leaves the racy window (at
    // most about 4 s on), where it was reported on every scan until then
    // (8078 times in 3.3 s for one write of 1.25 MiB, lookout 0.8.1).
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const cap = @import("../Snapshot.zig").content_hash_cap;
    for ([_]struct { size: usize, reports: usize }{
        .{ .size = cap * 5 / 8, .reports = 1 },
        .{ .size = cap * 5 / 4, .reports = 2 },
    }) |case| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        var watcher: Watcher = try .init(gpa, io, .{ .backend = .poll, .poll_interval = .fromMilliseconds(20), .latency = .fromMilliseconds(0) });
        defer watcher.deinit(io);
        try tmp.dir.writeFile(io, .{ .sub_path = "big.bin", .data = "" });
        _ = try wait.add(&watcher, io, root, .{});
        try wait.drain(&watcher, io);
        const data = try gpa.alloc(u8, case.size);
        defer gpa.free(data);
        @memset(data, 'x');
        try tmp.dir.writeFile(io, .{ .sub_path = "big.bin", .data = data });
        // Past the racy window: two 2 s ticks from the write.
        const began = std.Io.Clock.awake.now(io);
        var reports: usize = 0;
        while (began.untilNow(io, .awake).toMilliseconds() < 5000) {
            for (try watcher.poll(io, ms(100))) |event| {
                if (!std.mem.endsWith(u8, event.path, "big.bin")) continue;
                try expect.equal(Kind.modified, event.kind);
                reports += 1;
            }
        }
        try expect.equal(case.reports, reports);
    }
}

test "a burst of renames is paired across the reads it is split over" {
    // The kernel puts both halves of a rename in one read, but a burst
    // large enough to fill the read buffer splits one pair across two.
    // A half flushed at the end of its own read degrades into a removal
    // and a creation on a backend that says it pairs.
    //
    // The burst has to be one the kernel cannot lose, whatever else the
    // machine is doing, or what the test is left holding under load is
    // a record with holes and no claim to make about it. inotify's queue
    // is counted in events, sixteen thousand by default, and these eight
    // hundred do not reach it. The buffer Windows keeps between two reads
    // is the size of the read's, 128 KiB by default, and the records of
    // the whole burst come to under 96 KiB. Neither depends on how busy
    // the machine is, so neither loses any of it.
    //
    // FSEvents does. fseventsd, between the kernel and every client,
    // dropped part of this burst in 13 of 20 runs on a machine building
    // beside it, and nothing on lookout's side changes that. So FSEvents
    // is held to this claim in src/backend/FsEvents.zig ("a rename whose
    // halves arrive in two deliveries is one rename"), where every pair
    // is split across two deliveries by hand through the callback the
    // system calls, rather than a burst being hoped to split them and
    // not to drop.
    const backend = lookout.default_backend;
    if (!lookout.pairsRenames(backend) or backend == .fsevents) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const pairs = 400;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    for (0..pairs) |i| {
        var name: [64]u8 = undefined;
        try tmp.dir.writeFile(io, .{
            .sub_path = std.mem.print(&name, "before-{d}.txt", .{i}) catch unreachable,
            .data = "x",
        });
    }

    var watcher: Watcher = try .init(gpa, std.testing.io, .{
        .backend = backend,
        .max_dir_entries = 1_000_000,
    });
    defer watcher.deinit(io);
    _ = try wait.add(&watcher, io, root, .{});
    try wait.drain(&watcher, io);

    for (0..pairs) |i| {
        var from: [64]u8 = undefined;
        var to: [64]u8 = undefined;
        try tmp.dir.rename(
            std.mem.print(&from, "before-{d}.txt", .{i}) catch unreachable,
            tmp.dir,
            std.mem.print(&to, "after-{d}.txt", .{i}) catch unreachable,
            io,
        );
    }

    var renamed: usize = 0;
    var unpaired: usize = 0;
    var overflow: usize = 0;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.past(renamed == pairs or overflow != 0)) {
        for (try pace.poll(io, ms(200))) |event| switch (event.kind) {
            .renamed => {
                const from = event.from orelse {
                    unpaired += 1;
                    continue;
                };
                // Each new name joined to its own old one.
                const to_name = std.Io.Dir.path.basename(event.path);
                const from_name = std.Io.Dir.path.basename(from);
                try std.testing.expect(std.mem.startsWith(u8, to_name, "after-"));
                try std.testing.expect(std.mem.startsWith(u8, from_name, "before-"));
                try std.testing.expectEqualStrings(from_name["before-".len..], to_name["after-".len..]);
                renamed += 1;
            },
            .created, .removed => unpaired += 1,
            .overflow => overflow += 1,
            else => {},
        };
    }
    if (overflow != 0 or unpaired != 0) {
        std.debug.print("{d} paired, {d} unpaired, {d} overflow\n", .{ renamed, unpaired, overflow });
    }
    try expect.equal(@as(usize, 0), overflow);
    try expect.equal(@as(usize, 0), unpaired);
    try expect.equal(pairs, renamed);
}

test "the entry budget is one directory's, not a whole recursive watch's" {
    // `max_dir_entries` is documented as the entries of one watched
    // directory. The Windows backend counted every creation anywhere
    // under a recursive root against one number, so twelve directories
    // of a hundred and fifty entries overflowed a budget none of them
    // reached.
    //
    // The burst has to be one the system cannot lose, or an overflow
    // here is a loss it reported and not the budget. inotify's queue and
    // the Windows read buffer hold one directory's hundred and fifty
    // records whatever the machine is doing, and `kqueue` and `poll` list
    // the directories themselves. fseventsd does not: beside sixteen busy
    // processes it dropped part of this burst in 4 of 10 runs and said
    // so. So FSEvents is held to this claim in
    // src/backend/fsevents_test.zig ("the entry budget is one
    // directory's, with every creation delivered"), with the same
    // creations delivered by hand through the callback the system calls.
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for (backends) |backend| {
        if (backend == .fsevents) continue;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        for (0..12) |d| {
            var name: [16]u8 = undefined;
            try tmp.dir.createDirPath(io, std.mem.print(&name, "d{d}", .{d}) catch unreachable);
        }

        var watcher: Watcher = try .init(gpa, std.testing.io, .{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
            .max_dir_entries = 512,
        });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{ .recursive = true });
        try wait.drain(&watcher, io);

        // Drained as it goes, so that what is being measured is the
        // budget and not the kernel's own patience with a burst.
        var tally: Tally = .{};
        for (0..12) |d| {
            for (0..150) |i| {
                var name: [32]u8 = undefined;
                try tmp.dir.writeFile(io, .{
                    .sub_path = std.mem.print(&name, "d{d}/f{d}.txt", .{ d, i }) catch unreachable,
                    .data = "x",
                });
            }
            try tally.drain(io, &watcher);
        }
        try tally.drain(io, &watcher);
        if (tally.overflow != 0) {
            std.debug.print("{s}: {d} overflow for 12 x 150 under a 512 budget\n", .{
                @tagName(backend), tally.overflow,
            });
        }
        try expect.equal(@as(usize, 0), tally.overflow);
    }
}

test "a root deleted and recreated inside one window is not a move" {
    // `lookout.reportsRootMove` says which of three shapes a backend
    // gives when the watched path leaves the name it was added under.
    // A caller switches on it, so it is absolute. The Apple backend
    // decided between `renamed` and `removed` by asking whether the
    // root was there when the delivery was read, and a root deleted and
    // recreated before the read is there: it came back as `renamed`,
    // which is the one shape `reportsRootMove(.fsevents)` says it never
    // gives.
    //
    // What a backend may do here is say nothing at all -- a window
    // short enough closes over both halves, and a backend that learns
    // by listing may never see the gap. What none of them may do is
    // report a shape the predicate does not declare.
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    for (backends) |backend| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        try tmp.dir.createDirPath(io, "target");
        const target = try std.Io.Dir.path.join(gpa, &.{ root, "target" });
        defer gpa.free(target);

        var watcher: Watcher = try .init(gpa, std.testing.io, .{
            .backend = backend,
            .poll_interval = .fromMilliseconds(20),
        });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, target, .{});
        try wait.drain(&watcher, io);

        try tmp.dir.deleteDir(io, "target");
        try tmp.dir.createDirPath(io, "target");

        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.running()) {
            for (try pace.poll(io, ms(200))) |event| {
                if (!std.mem.eql(u8, event.path, target)) continue;
                if (event.kind != .renamed) continue;
                try expect.equal(
                    lookout.reportsRootMove(backend),
                    lookout.RootMove.renamed,
                );
            }
        }
    }
}

/// Polls until a change of `kind` to `path` is reported, or any change to it
/// for null. False when the backend's bound passed without one.
fn told(watcher: *Watcher, io: std.Io, path: []const u8, kind: ?Kind) !bool {
    var seen = false;
    var pace: wait.Pace = try .start(watcher);
    defer pace.end();
    while (try pace.until(seen)) {
        for (try pace.poll(io, ms(100))) |event| {
            if (!std.mem.eql(u8, event.path, path)) continue;
            if (kind) |wanted| if (event.kind != wanted) continue;
            seen = true;
        }
    }
    return seen;
}

test "what replaces a watched name goes on being watched" {
    // A file saved by renaming another over it, and a directory deleted
    // and made again, keep their names and are other objects. A backend
    // that registers each by a descriptor holds the old one's, which says
    // nothing of what happens to the new one.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (backends) |backend| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "sub");
        try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "one" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const file = try std.Io.Dir.path.join(gpa, &.{ root, "file" });
        defer gpa.free(file);
        const inner = try std.Io.Dir.path.join(gpa, &.{ root, "sub", "inner" });
        defer gpa.free(inner);

        var watcher: Watcher = try .init(gpa, io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{ .recursive = true });
        try wait.drain(&watcher, io);

        try tmp.dir.writeFile(io, .{ .sub_path = "next", .data = "one and two" });
        try tmp.dir.rename("next", tmp.dir, "file", io);
        try wait.drain(&watcher, io);
        // In place, so nothing in the directory changes: only the file's
        // own registration can say it.
        {
            var saved = try tmp.dir.openFile(io, "file", .{ .mode = .write_only });
            defer saved.close(io);
            try saved.writePositionalAll(io, "three, longer than it was", 0);
        }
        try wait.seen(&watcher, try told(&watcher, io, file, null));

        try tmp.dir.deleteTree(io, "sub");
        try tmp.dir.createDirPath(io, "sub");
        try wait.drain(&watcher, io);
        try tmp.dir.writeFile(io, .{ .sub_path = "sub/inner", .data = "x" });
        try wait.seen(&watcher, try told(&watcher, io, inner, .created));
    }
}

test "a polled root replaced by another directory at its name is gone" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "target");
    const target = try tmp.dir.realPathFileAlloc(io, "target", gpa);
    defer gpa.free(target);
    var watcher: Watcher = try .init(gpa, io, .{ .backend = .poll, .poll_interval = .fromMilliseconds(20) });
    defer watcher.deinit(io);
    const id = try watcher.add(io, target, .{ .recursive = true });
    try tmp.dir.deleteDir(io, "target");
    try tmp.dir.createDirPath(io, "target");
    const events = try watcher.poll(io, ms(0));
    try expect.equal(@as(usize, 1), events.len);
    try expect.equal(id, events[0].id);
    try expect.equal(Kind.removed, events[0].kind);
    try std.testing.expectEqualStrings(target, events[0].path);
    try expect.equal(@as(usize, 0), watcher.stats().registrations);
}

test "a directory replaced by another is told by a watch that does not go into it" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (backends) |backend| for ([_]lookout.Watcher.AddOptions{ .{}, .{ .recursive = true, .filter = .{ .max_depth = 1 } } }) |options| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        for ([_][]const u8{ "w/a", "w/b" }) |name| try tmp.dir.createDirPath(io, name);
        const root = try tmp.dir.realPathFileAlloc(io, "w", gpa);
        defer gpa.free(root);
        var watcher: Watcher = try .init(gpa, io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, options);
        try wait.drain(&watcher, io);

        // The two change names, through one the watch does not see.
        try tmp.dir.rename("w/a", tmp.dir, "aside", io);
        try tmp.dir.rename("w/b", tmp.dir, "w/a", io);
        try tmp.dir.rename("aside", tmp.dir, "w/b", io);
        var heard: [2]bool = @splat(false);
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(heard[0] and heard[1])) for (try pace.poll(io, ms(200))) |event| {
            try expect.equal(lookout.Target.directory, event.target);
            for ([_][]const u8{ "a", "b" }, &heard) |name, *is| {
                if (std.mem.eql(u8, std.Io.Dir.path.basename(event.path), name)) is.* = true;
            }
        };
        try wait.seen(&watcher, heard[0] and heard[1]);
    };
}

test "a root made again is heard of where its backend watches the name, and nowhere else" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (backends) |backend| for ([_]bool{ false, true }) |is_dir| {
        // As `lookout.Kind.removed` has it.
        const goes_on = switch (backend) {
            .fsevents => true,
            .windows => !is_dir,
            .auto, .kqueue, .inotify, .poll => false,
        };
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        if (is_dir) try tmp.dir.createDirPath(io, "root") else try tmp.dir.writeFile(io, .{ .sub_path = "root", .data = "x" });
        const root = try tmp.dir.realPathFileAlloc(io, "root", gpa);
        defer gpa.free(root);
        const inside = try std.Io.Dir.path.join(gpa, &.{ root, "inside" });
        defer gpa.free(inside);
        var watcher: Watcher = try .init(gpa, io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{});
        try wait.drain(&watcher, io);

        if (is_dir) try tmp.dir.deleteDir(io, "root") else try tmp.dir.deleteFile(io, "root");
        try std.testing.expect(try told(&watcher, io, root, .removed));
        try wait.drain(&watcher, io);

        if (is_dir) try tmp.dir.createDirPath(io, "root") else try tmp.dir.writeFile(io, .{ .sub_path = "root", .data = "y" });
        if (goes_on) {
            try std.testing.expect(try told(&watcher, io, root, if (is_dir) .removed else .created));
            try wait.drain(&watcher, io);
        }
        if (is_dir) try tmp.dir.writeFile(io, .{ .sub_path = "root/inside", .data = "y" });
        if (goes_on) {
            if (is_dir) try std.testing.expect(try told(&watcher, io, inside, .created));
        } else for (0..3) |_| try expect.equal(@as(usize, 0), (try watcher.poll(io, ms(100))).len);

        // Taken again, it is a watch on what is there, on every backend.
        watcher.remove(io, id);
        _ = try wait.add(&watcher, io, root, .{});
        try wait.drain(&watcher, io);
        try tmp.dir.writeFile(io, .{ .sub_path = if (is_dir) "root/inside" else "root", .data = "longer" });
        try std.testing.expect(try told(&watcher, io, if (is_dir) inside else root, .modified));
    };
}

test "a watched tree that goes with its ignore file is told, and the watcher goes on" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (backends) |backend| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        for ([_][]const u8{ "w/sub", "beside" }) |name| try tmp.dir.createDirPath(io, name);
        try tmp.dir.writeFile(io, .{ .sub_path = "w/.gitignore", .data = "*.o\n" });
        const root = try tmp.dir.realPathFileAlloc(io, "w", gpa);
        defer gpa.free(root);
        const beside = try tmp.dir.realPathFileAlloc(io, "beside", gpa);
        defer gpa.free(beside);
        const made = try std.Io.Dir.path.join(gpa, &.{ beside, "made" });
        defer gpa.free(made);
        var watcher: Watcher = try .init(gpa, io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{ .recursive = true, .filter = .{ .ignore_files = .{} } });
        _ = try wait.add(&watcher, io, beside, .{});
        try wait.drain(&watcher, io);

        // One poll reads both: the rules changed, and nothing is left to
        // apply them to.
        try tmp.dir.deleteTree(io, "w");
        try std.testing.expect(try told(&watcher, io, root, .removed));
        try tmp.dir.writeFile(io, .{ .sub_path = "beside/made", .data = "x" });
        try std.testing.expect(try told(&watcher, io, made, .created));
    }
}

/// Takes the way into the directory `name` away, or `error.SkipZigTest`
/// where permissions do not stop whoever runs the tests: its entries can
/// still be listed through a handle already open, and none looked at.
fn shut(dir: std.Io.Dir, io: std.Io, name: []const u8, entry: []const u8) !void {
    try dir.setFilePermissions(io, name, .fromMode(0o600), .{});
    if (dir.statFile(io, entry, .{})) |_| return error.SkipZigTest else |_| {}
}

test "a polled subdirectory that becomes unreadable is a hole, and the rest is still scanned" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "shut");
    try tmp.dir.createDirPath(io, "open");
    try tmp.dir.writeFile(io, .{ .sub_path = "shut/file", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const closed = try std.Io.Dir.path.join(gpa, &.{ root, "shut" });
    defer gpa.free(closed);
    const made = try std.Io.Dir.path.join(gpa, &.{ root, "open", "made" });
    defer gpa.free(made);
    var watcher: Watcher = try .init(gpa, io, .{ .backend = .poll, .poll_interval = .fromMilliseconds(20) });
    defer watcher.deinit(io);
    _ = try watcher.add(io, root, .{ .recursive = true });
    try expect.equal(@as(usize, 3), watcher.stats().registrations);

    defer tmp.dir.setFilePermissions(io, "shut", .fromMode(0o755), .{}) catch {};
    try shut(tmp.dir, io, "shut", "shut/file");
    try tmp.dir.writeFile(io, .{ .sub_path = "open/made", .data = "x" });
    var hole = false;
    var created = false;
    for (try watcher.poll(io, ms(0))) |event| {
        if (std.mem.eql(u8, event.path, closed) and event.kind == .unwatched) {
            try expect.equal(@as(?lookout.Refusal, .access_denied), event.refusal);
            hole = true;
        }
        if (std.mem.eql(u8, event.path, made) and event.kind == .created) created = true;
    }
    try std.testing.expect(hole);
    try std.testing.expect(created);
    // Said once, and nothing of it is left to fail the next scan.
    try expect.equal(@as(usize, 2), watcher.stats().registrations);
    for (try watcher.poll(io, ms(0))) |event| try std.testing.expect(event.kind != .unwatched);
}

test "a root that cannot be read any more ends its own watch, said once, and holds back no other" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // The two that read a directory again to say what changed in it.
    for ([_]lookout.Backend{ .poll, .kqueue }) |backend| {
        if (!lookout.supported(backend)) continue;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "shut");
        try tmp.dir.createDirPath(io, "open");
        try tmp.dir.writeFile(io, .{ .sub_path = "shut/file", .data = "x" });
        const closed = try tmp.dir.realPathFileAlloc(io, "shut", gpa);
        defer gpa.free(closed);
        const open = try tmp.dir.realPathFileAlloc(io, "open", gpa);
        defer gpa.free(open);
        const made = try std.Io.Dir.path.join(gpa, &.{ open, "made" });
        defer gpa.free(made);
        var watcher: Watcher = try .init(gpa, io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer watcher.deinit(io);
        const lost = try watcher.add(io, closed, .{});
        const kept = try watcher.add(io, open, .{});
        try wait.drain(&watcher, io);

        // The change in the closed one is the older, so the kernel's word
        // of it is ahead of the other's.
        defer tmp.dir.setFilePermissions(io, "shut", .fromMode(0o755), .{}) catch {};
        try tmp.dir.writeFile(io, .{ .sub_path = "shut/unseen", .data = "x" });
        try shut(tmp.dir, io, "shut", "shut/file");
        try tmp.dir.writeFile(io, .{ .sub_path = "open/made", .data = "x" });
        var ends: usize = 0;
        var created = false;
        {
            var pace: wait.Pace = try .start(&watcher);
            defer pace.end();
            while (try pace.past(created and ends != 0)) {
                for (try pace.poll(io, ms(50))) |event| {
                    if (event.id == lost) {
                        try expect.equal(Kind.unwatched, event.kind);
                        try expect.equal(@as(?lookout.Refusal, .access_denied), event.refusal);
                        try std.testing.expectEqualStrings(closed, event.path);
                        ends += 1;
                    } else {
                        try expect.equal(kept, event.id);
                        if (event.kind == .created and std.mem.eql(u8, event.path, made)) created = true;
                    }
                }
            }
        }
        try wait.seen(&watcher, created);
        try expect.equal(@as(usize, 1), ends);

        // Readable again, it is still over: nothing in it is reported, and
        // the path is the ended watch's until that is removed.
        try tmp.dir.setFilePermissions(io, "shut", .fromMode(0o755), .{});
        try tmp.dir.writeFile(io, .{ .sub_path = "shut/after", .data = "x" });
        try watcher.refilter(io, lost, .{});
        {
            var pace: wait.Pace = try .start(&watcher);
            defer pace.end();
            while (try pace.running()) {
                for (try pace.poll(io, ms(50))) |event| try std.testing.expect(event.id != lost);
            }
        }
        try expect.failure(error.PathAlreadyWatched, watcher.add(io, closed, .{}));
        watcher.remove(io, lost);
        _ = try watcher.add(io, closed, .{});
        const again = try std.Io.Dir.path.join(gpa, &.{ closed, "again" });
        defer gpa.free(again);
        try tmp.dir.writeFile(io, .{ .sub_path = "shut/again", .data = "x" });
        try wait.seen(&watcher, try told(&watcher, io, again, .created));
    }
}

test "a root refused for the moment keeps its watch, said once, and what changed is reported after" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Its listing on both, and on `poll` the look at its name too.
    for ([_]lookout.Backend{ .poll, .poll, .kqueue }, [_]bool{ true, false, false }) |backend, by_name| {
        if (!lookout.supported(backend)) continue;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "kept");
        const root = try tmp.dir.realPathFileAlloc(io, "kept", gpa);
        defer gpa.free(root);
        const made = try std.Io.Dir.path.join(gpa, &.{ root, "made" });
        defer gpa.free(made);
        var watcher: Watcher = try .init(gpa, io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer watcher.deinit(io);
        const id = try watcher.add(io, root, .{});
        try wait.drain(&watcher, io);

        const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
            .at = .{ .nth = if (by_name) .{ .call = .dirStatFile, .n = 1, .path = .{ .exact = root } } else .{ .call = .dirRead, .n = 1 } },
            .fault = .{ .fail = error.SystemResources },
            .times = 0,
        }} });
        defer fio.deinit();
        try tmp.dir.writeFile(io, .{ .sub_path = "kept/made", .data = "x" });
        var overflows: usize = 0;
        {
            var pace: wait.Pace = try .start(&watcher);
            defer pace.end();
            while (try pace.past(overflows != 0)) {
                wait.hurry(&watcher);
                for (try pace.poll(fio.io(), ms(20))) |event| {
                    try expect.equal(id, event.id);
                    try expect.equal(Kind.overflow, event.kind);
                    try std.testing.expectEqualStrings(root, event.path);
                    overflows += 1;
                }
            }
        }
        try expect.equal(@as(usize, 1), overflows);

        wait.hurry(&watcher);
        try wait.seen(&watcher, try told(&watcher, io, made, .created));
        switch (watcher.impl) {
            inline else => |*impl| if (@hasField(@TypeOf(impl.*), "tree")) try expect.equal(@as(usize, 0), impl.tree.postponed.count()),
        }
    }
}

test "a refused look is made again by a poll that nothing else ends" {
    // No timeout and no event: only the watcher's own deadline.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    if (!lookout.supported(.kqueue)) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const made = try std.Io.Dir.path.join(gpa, &.{ root, "made" });
    defer gpa.free(made);
    var watcher: Watcher = try .init(gpa, io, .{ .backend = .kqueue });
    defer watcher.deinit(io);
    _ = try watcher.add(io, root, .{});
    const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirRead, .n = 1 } },
        .fault = .{ .fail = error.SystemResources },
        .times = 0,
    }} });
    defer fio.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "made", .data = "x" });
    const lost = try watcher.poll(fio.io(), .none);
    try expect.equal(@as(usize, 1), lost.len);
    try expect.equal(Kind.overflow, lost[0].kind);
    const found = try watcher.poll(io, .none);
    try expect.equal(@as(usize, 1), found.len);
    try expect.equal(Kind.created, found[0].kind);
    try std.testing.expectEqualStrings(made, found[0].path);
}

test "a polled watch that ends does not keep the native backend from being looked at" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fs_type = @import("../filesystem.zig");
    const Fake = struct {
        fn read(_: std.mem.Allocator, _: std.Io, subject: []const u8) lookout.Filesystem {
            return if (std.mem.endsWith(u8, subject, "shut")) .network else .local;
        }
    };
    fs_type.test_access.source = Fake.read;
    defer fs_type.test_access.source = null;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "shut");
    try tmp.dir.createDirPath(io, "open");
    try tmp.dir.writeFile(io, .{ .sub_path = "shut/file", .data = "x" });
    const closed = try tmp.dir.realPathFileAlloc(io, "shut", gpa);
    defer gpa.free(closed);
    const open = try tmp.dir.realPathFileAlloc(io, "open", gpa);
    defer gpa.free(open);
    const made = try std.Io.Dir.path.join(gpa, &.{ open, "made" });
    defer gpa.free(made);
    var watcher: Watcher = try .init(gpa, io, .{ .poll_interval = .fromMilliseconds(20) });
    defer watcher.deinit(io);
    if (watcher.backend() == .poll) return error.SkipZigTest;
    _ = try wait.add(&watcher, io, open, .{});
    try wait.drain(&watcher, io);
    const polled = try watcher.add(io, closed, .{});
    try expect.equal(lookout.Backend.poll, watcher.capabilities(polled).?.backend);

    defer tmp.dir.setFilePermissions(io, "shut", .fromMode(0o755), .{}) catch {};
    try shut(tmp.dir, io, "shut", "shut/file");
    try tmp.dir.writeFile(io, .{ .sub_path = "open/made", .data = "x" });
    var seen = false;
    var ends: usize = 0;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(seen and ends != 0)) {
        for (try pace.poll(io, ms(50))) |event| {
            if (event.id == polled) {
                try expect.equal(Kind.unwatched, event.kind);
                try std.testing.expectEqualStrings(closed, event.path);
                ends += 1;
            } else if (std.mem.eql(u8, event.path, made)) seen = true;
        }
    }
    try wait.seen(&watcher, seen);
    try expect.equal(@as(usize, 1), ends);
}

test "the inotify queue filled past its limit is one overflow, and the watch goes on" {
    // The cross-backend `overflow` guarantee, from a kernel that really
    // lost something. `/proc/sys/fs/inotify/max_queued_events` bounds
    // the queue of one inotify instance -- 16384 by default -- and past
    // it "events in excess of this limit are dropped, but an
    // IN_Q_OVERFLOW event is always generated" (inotify(7)). Nothing
    // polls while the burst is written, so every creation queues, and
    // one more creation than the queue holds is a queue that overflowed
    // whatever else each creation produced.
    if (!lookout.supported(.inotify)) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const limit: usize = limit: {
        var buffer: [32]u8 = undefined;
        const text = std.Io.Dir.cwd().readFile(io, "/proc/sys/fs/inotify/max_queued_events", &buffer) catch
            break :limit 16_384;
        break :limit std.fmt.parseInt(usize, std.mem.trim(u8, text, " \n"), 10) catch 16_384;
    };
    // A host tuned far past the default would take this test minutes
    // to fill, and what it asserts is the kernel's contract, not the
    // host's setting.
    if (limit > 100_000) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var watcher: Watcher = try .init(gpa, std.testing.io, .{
        .backend = .inotify,
        .max_dir_entries = 1_000_000,
        .max_events = 0,
    });
    defer watcher.deinit(io);
    _ = try wait.add(&watcher, io, root, .{});
    try wait.drain(&watcher, io);

    try writeBurst(tmp.dir, limit + 1);

    // The kernel keeps one overflow record and queues it once, however
    // much was dropped while it sat there.
    var tally: Tally = .{};
    try tally.drain(io, &watcher);
    try expect.equal(@as(usize, 1), tally.overflow);
    try std.testing.expect(tally.created <= limit);

    // The watch is what it was: what happens next is reported.
    try tmp.dir.writeFile(io, .{ .sub_path = "after.txt", .data = "x" });
    const after = try std.Io.Dir.path.join(gpa, &.{ root, "after.txt" });
    defer gpa.free(after);
    var found = false;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(found)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (event.kind == .created and std.mem.eql(u8, event.path, after)) found = true;
        }
    }
    try wait.seen(&watcher, found);
}

// Last in the file on purpose. Ten thousand files created and then
// deleted is enough churn that the operating system loses track of what
// a watcher started just afterwards is looking at, and a test that
// asserts what a watcher remembers has no business running in that
// wake.
test "the delivery buffer is the size the caller asked for" {
    // The Apple backend held deliveries in a fixed 64 KiB buffer, which
    // at about a hundred and ten bytes a record is room for some six
    // hundred paths: a ten-thousand file burst lost 95% of itself and
    // said so as one `overflow`. The size is now the caller's, and the
    // default holds the burst.
    //
    // Nothing polls while the burst is delivered, so what the delivery
    // thread holds is read without draining it (`copyHeld`), and each
    // half waits for the delivery it is about rather than for a quiet
    // spell. A quiet spell is not the end of a burst: fseventsd was
    // measured pausing up to eight seconds in the middle of one, and
    // after losing track it reports the files it rescanned late and out
    // of order, after a file created once the burst was written.
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;
    if (!lookout.supported(.fsevents)) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const burst = 10_000;

    // At the floor: the buffer turns deliveries away once it is full, and
    // the one poll after that reports what it held and the loss.
    {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        var watcher: Watcher = try .init(gpa, std.testing.io, .{
            .backend = .fsevents,
            .buffer_bytes = .fromRaw(64 * 1024),
            .max_dir_entries = 1_000_000,
        });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{});
        try writeBurst(tmp.dir, burst);

        const held = try Held.await(&watcher, burst, .overflowed);
        try std.testing.expect(held.overflowed);

        var tally: Tally = .{};
        tally.count(try watcher.poll(io, ms(0)));
        try std.testing.expect(tally.overflow > 0);
        try std.testing.expect(tally.created < burst);
    }

    // At the default: room for all of it. The system either delivers
    // every file or says it lost track, which it does under load; either
    // way lookout's own buffer turns nothing away, and every file
    // delivered is reported. Nothing is printed on the way: a test that
    // writes to standard error is shown by the build runner as a failed
    // command, whatever it returns.
    {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        var watcher: Watcher = try .init(gpa, std.testing.io, .{
            .backend = .fsevents,
            .max_dir_entries = 1_000_000,
        });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{});
        try writeBurst(tmp.dir, burst);

        const held = try Held.await(&watcher, burst, .delivered);
        try std.testing.expect(!held.overflowed);

        var tally: Tally = .{};
        tally.count(try watcher.poll(io, ms(0)));
        // What a caller is promised: every file, or an `overflow` saying
        // that some are missing. A file lost without one is a bug.
        if (tally.created != burst) try std.testing.expect(tally.overflow > 0);
        // And the overflow is the system's: reported when it said it lost
        // track, and only then, since lookout's buffer lost nothing.
        try expect.equal(held.lost_track, tally.overflow > 0);
        // What arrived between the look and the poll is reported too.
        try std.testing.expect(tally.created >= held.created);
        try std.testing.expect(tally.created <= burst);
    }
}

/// What the Apple backend's delivery thread holds of a `writeBurst`, read
/// without draining it. See `the delivery buffer is the size the caller
/// asked for`.
const Held = struct {
    /// Distinct burst files the system has reported created.
    created: usize,
    /// The system said it lost track: `MustScanSubDirs` or a dropped flag.
    lost_track: bool,
    /// lookout's own buffer turned a delivery away.
    overflowed: bool,

    const Until = enum {
        /// lookout's buffer has turned a delivery away.
        overflowed,
        /// Every file has been delivered, the system has said it lost
        /// track, or lookout's buffer has turned a delivery away.
        delivered,
    };

    /// Waits for the burst itself: FSEvents promises no order across files
    /// and events, so no file written after the burst says the burst is in
    /// (under load fseventsd was seen delivering a control watcher's
    /// sentinels while this stream's backlog waited, 4153 of the 10 000 in,
    /// and handing a stream a change after a later one). What it waits for
    /// not held within `wait.Bounds.change` is fseventsd backed up, or the
    /// watcher losing it.
    fn await(watcher: *Watcher, burst: usize, until: Until) !Held {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        var seen = try std.bit_set.Dynamic.initEmpty(gpa, burst);
        defer seen.deinit(gpa);

        const began: std.Io.Timestamp = .now(io, .awake);
        const bound = (wait.Bounds{}).change;
        while (true) {
            const copy = try watcher.impl.fsevents.copyHeld(gpa);
            defer gpa.free(copy.bytes);
            var held: Held = .{ .created = 0, .lost_track = false, .overflowed = copy.overflowed };
            seen.unsetAll();
            var it = records.iterate(copy.bytes);
            while (try it.next()) |record| {
                const lost = records.flag.must_scan_sub_dirs | records.flag.user_dropped | records.flag.kernel_dropped;
                if (record.flags & lost != 0) held.lost_track = true;
                if (record.flags & records.flag.item_created == 0) continue;
                const name = std.Io.Dir.path.basename(record.path);
                if (!std.mem.startsWith(u8, name, "burst-entry-")) continue;
                const number = name["burst-entry-".len .. name.len - ".txt".len];
                const i = std.fmt.parseInt(usize, number, 10) catch continue;
                if (i < burst and !seen.isSet(i)) {
                    seen.set(i);
                    held.created += 1;
                }
            }
            const done = switch (until) {
                .overflowed => held.overflowed,
                .delivered => held.overflowed or held.lost_track or held.created == burst,
            };
            if (done) return held;
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > bound) {
                std.debug.print("fsevents: {d}/{d} of the burst held within {d} ms, and no loss reported: fseventsd delivered no more (backed up: the stream's latest event against the system's is below), or the watcher lost them\n", .{ held.created, burst, bound });
                wait.describeWatcher("watched", watcher);
                return error.FsEventsBackedUp;
            }
            try std.Io.sleep(io, .fromMilliseconds(20), .awake);
        }
    }
};

// A fresh watcher for each failure index makes every allocation in its
// first delivery fallible, including allocations after a reported prefix.
test "allocation failure during delivery on polling never leaves a quiet retry" {
    const io = std.testing.io;
    try deliveryFailure(io, .poll);
}

test "allocation failure during delivery on kqueue never leaves a quiet retry" {
    const io = std.testing.io;
    try deliveryFailure(io, .kqueue);
}

test "allocation failure during delivery on FSEvents never leaves a quiet retry" {
    const io = std.testing.io;
    try deliveryFailure(io, .fsevents);
}

test "allocation failure during delivery on inotify never leaves a quiet retry" {
    const io = std.testing.io;
    try deliveryFailure(io, .inotify);
}

test "allocation failure during delivery on Windows never leaves a quiet retry" {
    const io = std.testing.io;
    try deliveryFailure(io, .windows);
}

fn deliveryFailure(io: std.Io, backend: lookout.Backend) !void {
    if (!lookout.supported(backend)) return error.SkipZigTest;
    const testing = std.testing;
    for ([_]enum { create, rename, remove, modify, adopt }{ .create, .rename, .remove, .modify, .adopt }) |scenario| {
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var tmp = testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
            defer testing.allocator.free(root);
            if (scenario != .create and scenario != .adopt) {
                try tmp.dir.writeFile(testing.io, .{ .sub_path = "first", .data = "old" });
                try tmp.dir.writeFile(testing.io, .{ .sub_path = "last", .data = "old" });
            }
            var failing = testing.FailingAllocator.init(testing.allocator, .{});
            var watcher = try Watcher.init(failing.allocator(), std.testing.io, .{
                .backend = backend,
                .latency = .fromMilliseconds(0),
                .poll_interval = .fromMilliseconds(1),
            });
            defer watcher.deinit(io);
            const id = try wait.add(&watcher, io, root, .{ .recursive = true });
            try wait.drain(&watcher, io);
            switch (scenario) {
                .create, .modify => {
                    try tmp.dir.writeFile(testing.io, .{ .sub_path = "first", .data = "one more" });
                    try tmp.dir.writeFile(testing.io, .{ .sub_path = "last", .data = "two more" });
                },
                .rename => {
                    try tmp.dir.rename("first", tmp.dir, "first-moved", testing.io);
                    try tmp.dir.rename("last", tmp.dir, "last-moved", testing.io);
                },
                .remove => {
                    try tmp.dir.deleteFile(testing.io, "first");
                    try tmp.dir.deleteFile(testing.io, "last");
                },
                .adopt => {
                    try tmp.dir.createDirPath(testing.io, "child/deeper");
                    try tmp.dir.writeFile(testing.io, .{ .sub_path = "child/first", .data = "one" });
                    try tmp.dir.writeFile(testing.io, .{ .sub_path = "child/deeper/last", .data = "two" });
                },
            }
            failing.fail_index = failing.alloc_index + fail_index;
            // The poll returns with the delivery or its failure, however
            // late, up to `Bounds.sentinel`: a delivery the system has not
            // made by then is its starvation, named, and never a hang.
            const bound = (wait.Bounds{}).sentinel;
            const answer = watcher.poll(io, ms(bound));
            failing.fail_index = std.math.maxInt(usize);
            if (answer) |events| {
                if (events.len == 0) {
                    std.debug.print("{t}: no delivery within {d} ms of the changes: the system did not deliver to its stream\n", .{ backend, bound });
                    return error.DeliveryNotMade;
                }
                break;
            } else |err| try expect.equal(error.OutOfMemory, err);

            // A wake must not let a retry return before its loss notice.
            watcher.wake();
            var first = false;
            var last = false;
            var overflow = false;
            for (try watcher.poll(io, ms(0))) |event| {
                try expect.equal(id, event.id);
                if (event.kind == .overflow) {
                    try testing.expectEqualStrings(root, event.path);
                    overflow = true;
                }
                if (std.mem.endsWith(u8, event.path, "first")) first = true;
                if (std.mem.endsWith(u8, event.path, "last")) last = true;
            }
            // Already collected events alone cannot claim the delivery
            // was complete when a later allocation lost its tail.
            try testing.expect(overflow or (first and last));
            // Finishing the retained delivery must also rearm the backend.
            try tmp.dir.writeFile(testing.io, .{ .sub_path = "after", .data = "three" });
            var saw_after = false;
            var pace: wait.Pace = try .start(&watcher);
            defer pace.end();
            while (try pace.until(saw_after)) {
                for (try pace.poll(io, ms(200))) |event| {
                    if (event.kind == .created and std.mem.endsWith(u8, event.path, "after")) saw_after = true;
                }
            }
            // Not `wait.seen`: the overflow notice above is this test's own,
            // so a miss here is not the system losing track.
            if (!saw_after) {
                std.debug.print("{t}: the write after the recovered delivery was not reported, and the watcher is past it by its backend's bound (wait.Pace)\n", .{backend});
                return error.EventNotObserved;
            }
        }
        try testing.expect(fail_index > 0);
    }
}

test "allocation failure during delivery keeps every root pending through failed recovery" {
    const io = std.testing.io;
    const testing = std.testing;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(testing.io, "a");
        try tmp.dir.createDirPath(testing.io, "b");
        const a = try tmp.dir.realPathFileAlloc(testing.io, "a", testing.allocator);
        defer testing.allocator.free(a);
        const b = try tmp.dir.realPathFileAlloc(testing.io, "b", testing.allocator);
        defer testing.allocator.free(b);
        var failing = testing.FailingAllocator.init(testing.allocator, .{});
        var watcher = try Watcher.init(failing.allocator(), std.testing.io, .{
            .backend = .poll,
            .debounce = .fromMilliseconds(60_000),
            .latency = .fromMilliseconds(0),
        });
        defer watcher.deinit(io);
        const first = try wait.add(&watcher, io, a, .{});
        const last = try wait.add(&watcher, io, b, .{});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/change", .data = "x" });
        failing.fail_index = failing.alloc_index;
        try expect.failure(error.OutOfMemory, watcher.poll(io, ms(0)));
        failing.fail_index = failing.alloc_index + fail_index;
        watcher.wake();
        const answer = watcher.poll(io, ms(0));
        failing.fail_index = std.math.maxInt(usize);
        if (answer) |events| {
            try expectRecoveredRoots(events, first, last);
            break;
        } else |err| try expect.equal(error.OutOfMemory, err);
        watcher.wake();
        try expectRecoveredRoots(try watcher.poll(io, ms(0)), first, last);
        watcher.remove(io, first);
        try expect.equal(@as(usize, 0), (try watcher.poll(io, ms(0))).len);
    }
    try testing.expect(fail_index > 0);
}

fn expectRecoveredRoots(events: []const lookout.Event, first: lookout.WatchId, last: lookout.WatchId) !void {
    var saw_first = false;
    var saw_last = false;
    for (events) |event| {
        try expect.equal(Kind.overflow, event.kind);
        if (event.id == first) saw_first = true;
        if (event.id == last) saw_last = true;
    }
    try std.testing.expect(saw_first and saw_last);
}

test "recovery remains visible while a watch is waiting for its path" {
    const io = std.testing.io;
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const waiting = try std.Io.Dir.path.join(testing.allocator, &.{ root, "later" });
    defer testing.allocator.free(waiting);
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var watcher = try Watcher.init(failing.allocator(), std.testing.io, .{
        .backend = .poll,
        .latency = .fromMilliseconds(20),
        .poll_interval = .fromMilliseconds(1),
    });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, waiting, .{ .pending = true });
    failing.fail_index = failing.alloc_index;
    try expect.failure(error.OutOfMemory, watcher.poll(io, ms(0)));
    failing.fail_index = std.math.maxInt(usize);
    const events = try watcher.poll(io, ms(1));
    try expect.equal(@as(usize, 1), events.len);
    try expect.equal(id, events[0].id);
    try expect.equal(Kind.overflow, events[0].kind);
    try testing.expectEqualStrings(waiting, events[0].path);
}

test "filesystem identity reports two native case-distinct entries on sensitive roots" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (backends) |backend| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        if (!(identity.read(io, root).case_sensitive orelse false)) continue;
        var watcher = try Watcher.init(gpa, std.testing.io, .{ .backend = backend, .poll_interval = .fromMilliseconds(1), .latency = .fromMilliseconds(0) });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{});
        try tmp.dir.writeFile(io, .{ .sub_path = "Case", .data = "one" });
        try tmp.dir.writeFile(io, .{ .sub_path = "case", .data = "two" });
        var upper = false;
        var lower = false;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(upper and lower)) {
            for (try pace.poll(io, ms(100))) |event| {
                if (event.id != id or event.kind != .created) continue;
                upper = upper or std.mem.endsWith(u8, event.path, "Case");
                lower = lower or std.mem.endsWith(u8, event.path, "case");
            }
        }
        if (!(upper and lower)) return wait.missed(&watcher);
        try std.testing.expect(upper and lower);
    }
}

test "normalized filtering composes native names and keeps plain e and kernel spelling" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (backends) |backend| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        var watcher = try Watcher.init(gpa, std.testing.io, .{ .backend = backend, .poll_interval = .fromMilliseconds(1), .latency = .fromMilliseconds(0) });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{ .filter = .{ .ignore = &.{"[é]"}, .case = .sensitive, .normalization = .nfc } });
        try tmp.dir.writeFile(io, .{ .sub_path = "é", .data = "one" });
        try tmp.dir.writeFile(io, .{ .sub_path = "e\u{301}", .data = "two" });
        try tmp.dir.writeFile(io, .{ .sub_path = "e", .data = "plain" });
        var plain = false;
        // The whole pace, past the plain name too: an excluded name reported
        // late shows within it.
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.past(plain)) {
            for (try pace.poll(io, ms(100))) |event| {
                if (event.id != id) continue;
                try std.testing.expect(!std.mem.endsWith(u8, event.path, "é"));
                try std.testing.expect(!std.mem.endsWith(u8, event.path, "e\u{301}"));
                if (std.mem.endsWith(u8, event.path, std.Io.Dir.path.sep_str ++ "e")) plain = true;
            }
        }
        try wait.seen(&watcher, plain);
    }
}

test "filesystem identity canonicalizes existing Unicode root aliases before claiming them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "café");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const stored = try std.Io.Dir.path.join(gpa, &.{ root, "café" });
    defer gpa.free(stored);
    const alias = try std.Io.Dir.path.join(gpa, &.{ root, "cafe\u{301}" });
    defer gpa.free(alias);
    // Establish equivalence from the filesystem itself, with no OS guess.
    _ = std.Io.Dir.cwd().statFile(io, alias, .{}) catch return error.SkipZigTest;
    var watcher = try Watcher.init(gpa, std.testing.io, .{ .backend = .poll });
    defer watcher.deinit(io);
    _ = try wait.add(&watcher, io, stored, .{});
    try expect.failure(error.PathAlreadyWatched, wait.add(&watcher, io, alias, .{}));
}
