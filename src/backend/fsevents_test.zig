//! Watcher integration scenarios for fsevents.
const std = @import("std");
const expect = @import("shakedown").expect;
const wait = @import("../testing/timeout.zig");
const Io = std.Io;
const lookout = @import("../lookout.zig");
const ms = @import("../testing/timeout.zig").ms;
const LockProbe = @import("shakedown").alloc.LockProbe;
const checkpoint_format = @import("../Checkpoint/format.zig");
const path_cmp = @import("../path.zig");
const identity = @import("../identity.zig");
const records = @import("fsevents/records.zig");
const Record = records.Record;
const Target = lookout.Target;
const WatchId = lookout.WatchId;
const flag = records.flag;
const FsEvents = @import("FsEvents.zig");

const Asking = access.Asking;
const settled = access.settled;
const access = @import("FsEvents.zig").test_access;
const Baseline = @import("../Baseline.zig");
const shakedown = @import("shakedown");
const Checkpoint = @import("../Checkpoint.zig");
const c = access.c;
const synthesize = access.synthesize;
const CoreServices = @import("fsevents/CoreServices.zig");
const aegis = @import("aegis");

/// Walks what the watcher's new watches are to know, as its next polls
/// would, so a test can take what follows `add` from there.
fn seeded(watcher: *lookout.Watcher, io: Io) !void {
    try watcher.impl.fsevents.seedWhole(io, &watcher.batch);
}

/// A checkpoint, once the watches are seeded: none is taken before.
fn seededCheckpoint(watcher: *lookout.Watcher, io: Io, gpa: std.mem.Allocator) !?Checkpoint {
    try seeded(watcher, io);
    return watcher.checkpoint(gpa);
}

test "FSEvents access failures preserve known paths and report an incomplete answer" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "kept", .data = "one" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const kept = try std.Io.Dir.path.join(gpa, &.{ root, "kept" });
    defer gpa.free(kept);

    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{});
    try seeded(&watcher, io);
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;
    inline for (.{ error.AccessDenied, error.SystemResources }) |failure| {
        const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
            .at = .{ .nth = .{ .call = .dirStatFile, .n = 1, .path = .{ .suffix = "kept" } } },
            .fault = .{ .fail = failure },
            .times = 0,
        }} });
        defer fio.deinit();
        const failing = fio.io();
        try testing.expect(!try records.pairs(
            .{ .id = id, .path = kept, .flags = flag.item_renamed, .event = 0 },
            .{ .id = id, .path = root, .flags = flag.item_renamed, .event = 0 },
            Asking{ .f = f, .io = failing },
        ));
        try access.reportPlain(f, failing, &watcher.batch, .{ .id = id, .path = kept, .flags = flag.item_removed, .event = 0 }, stream);
        try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
        try expect.equal(lookout.Kind.overflow, watcher.batch.events.items[0].kind);
        try testing.expectEqualStrings(root, watcher.batch.events.items[0].path);
        try testing.expect(f.known.contains(.{ .id = id, .path = kept }));
        watcher.batch.reset(gpa);
    }
    // A cancel is no answer about the path: it reaches the caller, and
    // nothing is reported or forgotten.
    const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirStatFile, .n = 1, .path = .{ .suffix = "kept" } } },
        .fault = .{ .fail = error.Canceled },
        .times = 0,
    }} });
    defer fio.deinit();
    const canceling = fio.io();
    try expect.failure(error.Canceled, records.pairs(
        .{ .id = id, .path = kept, .flags = flag.item_renamed, .event = 0 },
        .{ .id = id, .path = root, .flags = flag.item_renamed, .event = 0 },
        Asking{ .f = f, .io = canceling },
    ));
    try expect.failure(error.Canceled, access.reportPlain(f, canceling, &watcher.batch, .{ .id = id, .path = kept, .flags = flag.item_removed, .event = 0 }, stream));
    try expect.equal(@as(usize, 0), watcher.batch.events.items.len);
    try testing.expect(f.known.contains(.{ .id = id, .path = kept }));
}

test "what FSEvents names and lookout cannot look into is told of its watch, and the delivery is done with" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "mnt");
    const mount = try std.Io.Dir.path.join(gpa, &.{ root, "mnt" });
    defer gpa.free(mount);
    const made = try std.Io.Dir.path.join(gpa, &.{ root, "made" });
    defer gpa.free(made);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true });
    try seeded(&watcher, io);
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;
    stopDeliveries(f, stream);
    watcher.batch.reset(gpa);

    // A directory that arrived, and one that took the place of another,
    // whose insides cannot be listed.
    try tmp.dir.createDirPath(io, "made/inside");
    const listing = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .suffix = "made" } } },
        .fault = .{ .fail = error.SystemResources },
        .times = 0,
    }} });
    defer listing.deinit();
    for ([_]u32{ flag.item_created, flag.item_removed }) |what| {
        try access.reportPlain(f, listing.io(), &watcher.batch, .{ .id = id, .path = made, .flags = what | flag.item_is_dir, .event = 0 }, stream);
        try expectTold(&watcher, id, .overflow, root);
        watcher.batch.reset(gpa);
    }
    // Refused only for the moment, it is asked for again, and what is in it
    // is then known.
    const inside = try std.Io.Dir.path.join(gpa, &.{ made, "inside" });
    defer gpa.free(inside);
    try testing.expect(!f.known.contains(.{ .id = id, .path = inside }));
    try testing.expect(f.owes());
    try f.retry(io, &watcher.batch);
    try f.seedWhole(io, &watcher.batch);
    try testing.expect(f.known.contains(.{ .id = id, .path = inside }));
    try testing.expect(!f.owes());
    try expectTold(&watcher, id, .overflow, root);
    watcher.batch.reset(gpa);

    // A mount the stream does not see past, where no stream that would can
    // be made: the watch goes on, and the mount is a hole in it when that is
    // for good.
    if (!stream.persistent) return;
    for ([_]anyerror{ error.AccessDenied, error.SystemResources }) |failure| {
        const starting = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
            .at = .{ .nth = .{ .call = .dirStatFile, .n = 1, .path = .{ .exact = root } } },
            .fault = .{ .fail = failure },
            .times = 0,
        }} });
        defer starting.deinit();
        const passes = failure == error.SystemResources;
        try synthesize(gpa, stream, &.{.{ .path = mount, .flags = flag.mount | flag.item_is_dir }});
        try access.drain(f, starting.io(), &watcher.batch);
        try expectTold(&watcher, id, .overflow, root);
        if (passes) {
            try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
        } else try expectTold(&watcher, id, .unwatched, mount);
        try expect.equal(passes, f.owes());
        // Nothing of the delivery is left to be read again, and what is
        // refused again has been told.
        watcher.batch.reset(gpa);
        try access.drain(f, starting.io(), &watcher.batch);
        try f.retry(starting.io(), &watcher.batch);
        try expect.equal(@as(usize, 0), watcher.batch.events.items.len);
        try testing.expect(f.streams.get(id).? == stream);
    }
    // Asked again, the stream that sees past it takes over, and what it did
    // not see until then is told.
    try f.retry(io, &watcher.batch);
    try testing.expect(!f.streams.get(id).?.persistent);
    try testing.expect(!f.owes());
    try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
    try expectTold(&watcher, id, .overflow, root);
}

test "a directory the first walk was refused is a hole in it, listed again later, and the rest is known" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b", "c" }) |name| try tmp.dir.createDirPath(io, name);
    for ([_][]const u8{ "a/old", "a/kept", "b/old", "c/old" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var paths: [5][]u8 = undefined;
    for (&paths, [_][]const u8{ "a", "a/old", "a/kept", "b/old", "c/old" }) |*path, sub| path.* = try std.Io.Dir.path.join(gpa, &.{ root, sub });
    defer for (paths) |path| gpa.free(path);
    const shut, const in_shut, const kept, const removed, const written = paths;

    for ([_]anyerror{ error.ProcessFdQuotaExceeded, error.NameTooLong }) |failure| {
        const passes = failure == error.ProcessFdQuotaExceeded;
        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{ .recursive = true });
        const f = &watcher.impl.fsevents;
        const stream = f.streams.get(id).?;
        stopDeliveries(f, stream);
        const refusing = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
            .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .exact = shut } } },
            .fault = .{ .fail = failure },
            .times = 0,
        }} });
        defer refusing.deinit();
        try f.seedWhole(refusing.io(), &watcher.batch);
        try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
        try expectTold(&watcher, id, .overflow, root);
        try expect.equal(passes, f.owes());
        for ([_][]const u8{ shut, removed, written }) |path| try testing.expect(f.known.contains(.{ .id = id, .path = path }));
        try testing.expect(!f.known.contains(.{ .id = id, .path = kept }));
        watcher.batch.reset(gpa);

        if (passes) {
            // Refused again, it has been told. A change in it meanwhile is
            // read from the file's own times.
            try f.retry(io, &watcher.batch);
            try f.seedWhole(refusing.io(), &watcher.batch);
            try expect.equal(@as(usize, 0), watcher.batch.events.items.len);
            try testing.expect(f.owes());
            try tmp.dir.writeFile(io, .{ .sub_path = "a/old", .data = "changed" });
            try synthesize(gpa, stream, &.{.{ .path = in_shut, .flags = flag.item_modified }});
            try access.drain(f, io, &watcher.batch);
            try expectTold(&watcher, id, .modified, in_shut);
            watcher.batch.reset(gpa);

            // Listed at last, the tree is whole, which is told once.
            try f.retry(io, &watcher.batch);
            try f.seedWhole(io, &watcher.batch);
            try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
            try expectTold(&watcher, id, .overflow, root);
            try testing.expect(!f.owes());
            try testing.expect(f.known.contains(.{ .id = id, .path = kept }));
            watcher.batch.reset(gpa);
        }

        try tmp.dir.deleteFile(io, "b/old");
        try tmp.dir.writeFile(io, .{ .sub_path = "c/old", .data = "changed" });
        try synthesize(gpa, stream, &.{
            .{ .path = removed, .flags = flag.item_removed },
            .{ .path = written, .flags = flag.item_modified },
        });
        try access.drain(f, io, &watcher.batch);
        try expectTold(&watcher, id, .removed, removed);
        try expectTold(&watcher, id, .modified, written);
        try tmp.dir.writeFile(io, .{ .sub_path = "b/old", .data = "x" });
    }
}

/// Deletes the folder `gone` at the call it is planned for.
const Vanishing = struct {
    dir: Io.Dir,
    deleted: bool = false,
    hook: shakedown.Hook = .{ .run = vanish },

    fn vanish(hook: *shakedown.Hook, io: Io) void {
        const v: *Vanishing = @fieldParentPtr("hook", hook);
        v.deleted = if (v.dir.deleteDir(io, "gone")) |_| true else |_| false;
    }
};

test "a directory gone between its listing and the look at its device is no mount" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "gone");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const gone = try std.Io.Dir.path.join(gpa, &.{ root, "gone" });
    defer gpa.free(gone);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true, .filter = .{ .ignore_files = .{} } });
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;
    stopDeliveries(f, stream);
    try expect.equal(@as(usize, 0), watcher.batch.events.items.len);

    // The walk opens the root to list it, and the filter opens it again for
    // its ignore files at the first entry of that listing: between the two
    // and the look at the entry's device.
    var vanishing: Vanishing = .{ .dir = tmp.dir };
    const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirOpenDir, .n = 2, .path = .{ .exact = root } } },
        .fault = .{ .call = .{ .hook = &vanishing.hook } },
    }} });
    defer fio.deinit();
    try f.seedWhole(fio.io(), &watcher.batch);
    try testing.expect(vanishing.deleted);

    // Nothing was lost, and the stream is the one the watch had.
    try expect.equal(@as(usize, 0), watcher.batch.events.items.len);
    try testing.expect(f.streams.get(id).? == stream);
    try testing.expect(!f.owes());

    // It was listed, so its removal is told.
    try testing.expect(f.known.contains(.{ .id = id, .path = gone }));
    try synthesize(gpa, stream, &.{.{ .path = gone, .flags = flag.item_removed | flag.item_is_dir }});
    try access.drain(f, io, &watcher.batch);
    try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
    try expectTold(&watcher, id, .removed, gone);
}

/// Fails unless the watcher's batch holds a `kind` at `path` for `id`.
fn expectTold(watcher: *const lookout.Watcher, id: WatchId, kind: lookout.Kind, path: []const u8) !void {
    for (watcher.batch.events.items) |event| {
        if (event.id == id and event.kind == kind and std.mem.eql(u8, event.path, path)) return;
    }
    return error.EventNotPushed;
}

test "the flags that say the system lost track are one overflow, and the watch goes on" {
    // FSEvents.h on `kFSEventStreamEventFlagMustScanSubDirs`: "Your
    // application must rescan not just the directory given in the event,
    // but all its children, recursively. This can happen if there was a
    // problem whereby events were coalesced hierarchically", with
    // `UserDropped` and `KernelDropped` set beside it to say where. A
    // hundred thousand creations against the smallest buffer this
    // backend takes did not make the kernel set any of the three -- the
    // callback is a bounded copy, so this process is never the
    // bottleneck -- so the delivery is made by hand, through the
    // callback the system calls and the buffer it writes.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    const sub = try std.Io.Dir.path.join(gpa, &.{ root, "sub" });
    defer gpa.free(sub);
    const file = try std.Io.Dir.path.join(gpa, &.{ root, "a.txt" });
    defer gpa.free(file);

    // The caller's half of the contract: seeded where the watch is taken.
    var baseline: Baseline = try .seed(gpa, io, root, .{ .recursive = true });
    defer baseline.deinit();

    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const tree = try wait.add(&watcher, io, root, .{ .recursive = true });
    const single = try wait.add(&watcher, io, file, .{});
    try wait.drain(&watcher, io);
    const f = &watcher.impl.fsevents;

    // What the lost events would have carried.
    try tmp.dir.writeFile(io, .{ .sub_path = "missed.txt", .data = "x" });

    // One delivery, the three flags across it, at the root and below it:
    // one overflow, against the root.
    try synthesize(gpa, f.streams.get(tree).?, &.{
        .{ .path = root, .flags = flag.must_scan_sub_dirs | flag.kernel_dropped },
        .{ .path = sub, .flags = flag.must_scan_sub_dirs | flag.user_dropped },
        .{ .path = root, .flags = flag.must_scan_sub_dirs },
    });
    try expectOneOverflow(io, &watcher, tree, root, .directory);

    // The tree read again, which is what the event asks for.
    var recovered = false;
    for (try baseline.diff(io)) |change| {
        if (change.kind == .created and std.mem.endsWith(u8, change.path, "missed.txt")) recovered = true;
    }
    try testing.expect(recovered);

    // A watch on a file has its stream on the parent directory, and the
    // loss is reported there: a path the watch wants no event for, and
    // the one place its events could have been lost.
    try synthesize(gpa, f.streams.get(single).?, &.{
        .{ .path = root, .flags = flag.must_scan_sub_dirs | flag.kernel_dropped },
    });
    try expectOneOverflow(io, &watcher, single, file, .file);

    // A loss coalesced above the root took the root's events with it.
    try synthesize(gpa, f.streams.get(tree).?, &.{
        .{ .path = std.Io.Dir.path.dirname(root).?, .flags = flag.user_dropped },
    });
    try expectOneOverflow(io, &watcher, tree, root, .directory);

    // And both watches are still watching.
    try tmp.dir.writeFile(io, .{ .sub_path = "after.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one and two" });
    const after = try std.Io.Dir.path.join(gpa, &.{ root, "after.txt" });
    defer gpa.free(after);
    var saw_after = false;
    var saw_file = false;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(saw_after and saw_file)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (event.id == tree and event.kind == .created and std.mem.eql(u8, event.path, after)) saw_after = true;
            if (event.id == single and event.kind == .modified and std.mem.eql(u8, event.path, file)) saw_file = true;
        }
    }
    if (!(saw_after and saw_file)) return wait.missed(&watcher);
    try testing.expect(saw_after);
    try testing.expect(saw_file);
}

extern "c" fn renamex_np(from: [*:0]const u8, to: [*:0]const u8, flags: c_uint) c_int;

/// `RENAME_SWAP`.
const rename_swap = 2;

test "a directory that takes another's name is told, and what is in it is known" {
    // The records are the ones the system sends for each: a name a rename
    // left and took has two.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const Case = enum { swapped, over_an_empty_one, with_a_file };
    for ([_]Case{ .swapped, .over_an_empty_one, .with_a_file }) |case| for ([_]bool{ true, false }) |walked| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "w/a");
        try tmp.dir.writeFile(io, .{ .sub_path = "w/a/one", .data = "x" });
        switch (case) {
            .swapped => {
                try tmp.dir.createDirPath(io, "w/b");
                try tmp.dir.writeFile(io, .{ .sub_path = "w/b/two", .data = "x" });
            },
            .over_an_empty_one => try tmp.dir.createDirPath(io, "w/b"),
            .with_a_file => try tmp.dir.writeFile(io, .{ .sub_path = "w/b", .data = "x" }),
        }
        const root = try tmp.dir.realPathFileAlloc(io, "w", gpa);
        defer gpa.free(root);
        const a = try std.Io.Dir.path.joinZ(gpa, &.{ root, "a" });
        defer gpa.free(a);
        const b = try std.Io.Dir.path.joinZ(gpa, &.{ root, "b" });
        defer gpa.free(b);
        const one = try std.Io.Dir.path.join(gpa, &.{ b, "one" });
        defer gpa.free(one);
        const two = try std.Io.Dir.path.join(gpa, &.{ a, "two" });
        defer gpa.free(two);

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{ .recursive = true });
        const f = &watcher.impl.fsevents;
        const stream = f.streams.get(id).?;
        // Not walked yet, what was at the names is not known.
        if (walked) try seeded(&watcher, io);
        stopDeliveries(f, stream);

        const dir = flag.item_renamed | flag.item_is_dir;
        const file = flag.item_renamed | flag.item_is_file;
        switch (case) {
            .swapped => {
                try expect.equal(@as(c_int, 0), renamex_np(a, b, rename_swap));
                try synthesize(gpa, stream, &.{ .{ .path = b, .flags = dir }, .{ .path = b, .flags = dir }, .{ .path = a, .flags = dir }, .{ .path = a, .flags = dir } });
            },
            .over_an_empty_one => {
                // From outside the watch, so there is no other half.
                try tmp.dir.rename("w/a", tmp.dir, "out", io);
                try synthesize(gpa, stream, &.{.{ .path = a, .flags = dir }});
                try access.drain(f, io, &watcher.batch);
                try access.resolveHeld(f, io, &watcher.batch);
                try expectTold(&watcher, id, .removed, a);
                try tmp.dir.rename("out", tmp.dir, "w/b", io);
                try synthesize(gpa, stream, &.{ .{ .path = b, .flags = dir }, .{ .path = b, .flags = dir } });
            },
            .with_a_file => {
                try expect.equal(@as(c_int, 0), renamex_np(a, b, rename_swap));
                try synthesize(gpa, stream, &.{ .{ .path = b, .flags = dir }, .{ .path = b, .flags = dir | file }, .{ .path = a, .flags = file }, .{ .path = a, .flags = dir | file } });
            },
        }
        try access.drain(f, io, &watcher.batch);
        try access.resolveHeld(f, io, &watcher.batch);
        // Of a file where nobody knows of a directory, the name holds one.
        const at_a: lookout.Kind = if (case == .with_a_file and !walked) .created else .removed;
        try expectTold(&watcher, id, at_a, a);
        try expectTold(&watcher, id, .removed, b);
        // What the walk had yet to find is known by the time it is over.
        try seeded(&watcher, io);
        try testing.expect(f.known.contains(.{ .id = id, .path = one }));
        try expect.equal(case == .swapped, f.known.contains(.{ .id = id, .path = two }));
        const old_one = try std.Io.Dir.path.join(gpa, &.{ a, "one" });
        defer gpa.free(old_one);
        try testing.expect(!f.known.contains(.{ .id = id, .path = old_one }));
        try expect.equal(@as(usize, 2), watcher.batch.events.items.len);
    };
}

test "a watched file whose directory, or one above it, is moved is removed, and created when it is back" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_][2][]const u8{ .{ "up/dir", "up/moved" }, .{ "up", "moved" } }) |names| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "up/dir");
        try tmp.dir.writeFile(io, .{ .sub_path = "up/dir/file", .data = "x" });
        const file = try tmp.dir.realPathFileAlloc(io, "up/dir/file", gpa);
        defer gpa.free(file);
        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, file, .{});
        try wait.drain(&watcher, io);

        for ([_]lookout.Kind{ .removed, .created }) |kind| {
            const from: usize, const to: usize = if (kind == .removed) .{ 0, 1 } else .{ 1, 0 };
            try tmp.dir.rename(names[from], tmp.dir, names[to], io);
            var told: usize = 0;
            var pace: wait.Pace = try .start(&watcher);
            defer pace.end();
            while (try pace.until(told != 0)) for (try pace.poll(io, ms(200))) |event| {
                try testing.expectEqualStrings(file, event.path);
                try expect.equal(kind, event.kind);
                told += 1;
            };
            try wait.seen(&watcher, told != 0);
            // Once: what the system says of the move after that adds nothing.
            for (0..3) |_| told += (try pace.poll(io, ms(100))).len;
            try expect.equal(@as(usize, 1), told);
        }
    }
}

test "a watched file is looked at when its directory is moved, and only another one there is told" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dir");
    try tmp.dir.createDirPath(io, "other");
    for ([_][]const u8{ "dir/file", "other/file" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    const dir = try tmp.dir.realPathFileAlloc(io, "dir", gpa);
    defer gpa.free(dir);
    const file = try tmp.dir.realPathFileAlloc(io, "dir/file", gpa);
    defer gpa.free(file);
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, file, .{});
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;
    stopDeliveries(f, stream);
    const moved: access.Synthetic = .{ .path = dir, .flags = flag.root_changed, .event = 0 };

    // Moved and back before anyone looked.
    try tmp.dir.rename("dir", tmp.dir, "away", io);
    try tmp.dir.rename("away", tmp.dir, "dir", io);
    try synthesize(gpa, stream, &.{moved});
    try access.drain(f, io, &watcher.batch);
    try expect.equal(@as(usize, 0), watcher.batch.events.items.len);

    // The system will not say.
    const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirStatFile, .n = 1, .path = .{ .exact = file } } },
        .fault = .{ .fail = error.SystemResources },
    }} });
    defer fio.deinit();
    try synthesize(gpa, stream, &.{moved});
    try access.drain(f, fio.io(), &watcher.batch);
    try expectTold(&watcher, id, .overflow, file);
    try forgetEvents(&watcher, io);

    // Another directory in its place, with a file of the same name.
    try tmp.dir.rename("dir", tmp.dir, "away", io);
    try tmp.dir.rename("other", tmp.dir, "dir", io);
    try synthesize(gpa, stream, &.{moved});
    try access.drain(f, io, &watcher.batch);
    try expectTold(&watcher, id, .removed, file);
    try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
    try synthesize(gpa, stream, &.{moved});
    try access.drain(f, io, &watcher.batch);
    try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
}

test "a watched directory made anew at its name is known for what is in it" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "w");
    try tmp.dir.writeFile(io, .{ .sub_path = "w/file", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, "w", gpa);
    defer gpa.free(root);
    const file = try std.Io.Dir.path.join(gpa, &.{ root, "file" });
    defer gpa.free(file);
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true });
    try seeded(&watcher, io);
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;
    stopDeliveries(f, stream);
    try forgetEvents(&watcher, io);

    // Said once as it goes and once as another is made, as the system does.
    try tmp.dir.rename("w", tmp.dir, "away", io);
    for (0..2) |_| {
        try synthesize(gpa, stream, &.{.{ .path = root, .flags = flag.root_changed, .event = 0 }});
        try access.drain(f, io, &watcher.batch);
        try expectTold(&watcher, id, .removed, root);
        try seeded(&watcher, io);
        try testing.expect(!f.known.contains(.{ .id = id, .path = file }));
        try forgetEvents(&watcher, io);
        try tmp.dir.createDirPath(io, "w");
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "w/file", .data = "another" });
    try synthesize(gpa, stream, &.{.{ .path = file, .flags = flag.item_created | flag.item_is_file }});
    try access.drain(f, io, &watcher.batch);
    try expectTold(&watcher, id, .created, file);
}

/// The two ways a loss is said: by the system, of a directory, and by the
/// delivery buffer, of all there is.
const Lost = enum { by_system, by_buffer };

fn lose(gpa: std.mem.Allocator, f: *FsEvents, stream: anytype, how: Lost, at: []const u8) !void {
    switch (how) {
        .by_system => try synthesize(gpa, stream, &.{.{ .path = at, .flags = flag.must_scan_sub_dirs | flag.kernel_dropped }}),
        .by_buffer => {
            var held = f.sink.delivery.acquire();
            defer held.deinit();
            held.value().overflowed = true;
        },
    }
}

/// Hands over what the batch holds, unlooked at.
fn forgetEvents(watcher: *lookout.Watcher, io: Io) !void {
    _ = try watcher.poll(io, ms(0));
    _ = try watcher.poll(io, ms(0));
    try expect.equal(@as(usize, 0), watcher.batch.events.items.len);
}

test "after a loss, what was made or removed inside it is known for what it is" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]Lost{ .by_system, .by_buffer }) |how| for ([_][]const u8{ "", "sub" }) |place| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "sub/deep");
        for ([_][]const u8{ "sub/gone", "sub/kept", "sub/deep/below" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const at = if (place.len == 0) try gpa.dupe(u8, root) else try std.Io.Dir.path.join(gpa, &.{ root, place });
        defer gpa.free(at);
        const missed = try std.Io.Dir.path.join(gpa, &.{ root, "sub", "missed" });
        defer gpa.free(missed);
        const gone = try std.Io.Dir.path.join(gpa, &.{ root, "sub", "gone" });
        defer gpa.free(gone);
        const kept = try std.Io.Dir.path.join(gpa, &.{ root, "sub", "kept" });
        defer gpa.free(kept);
        const inside = try std.Io.Dir.path.join(gpa, &.{ gone, "inside" });
        defer gpa.free(inside);

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{ .recursive = true });
        try seeded(&watcher, io);
        const f = &watcher.impl.fsevents;
        const stream = f.streams.get(id).?;
        stopDeliveries(f, stream);
        try forgetEvents(&watcher, io);

        // Neither has a record: they are what was lost.
        try tmp.dir.writeFile(io, .{ .sub_path = "sub/missed", .data = "x" });
        try tmp.dir.deleteFile(io, "sub/gone");
        // Several losses, the walk under way or not, are one walk.
        for (0..3) |_| {
            try lose(gpa, f, stream, how, at);
            try access.drain(f, io, &watcher.batch);
            try expect.equal(@as(usize, 1), f.seeding.count());
            try expect.equal(@as(usize, 1), f.seeding.values()[0].walker.unlisted.count());
            // What the walk has not come to yet is no baseline to go on from.
            try expect.equal(@as(?Checkpoint, null), try watcher.checkpoint(gpa));
        }
        // The caller is told to look, and nothing of what the walk finds.
        try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
        try expectTold(&watcher, id, .overflow, root);
        const revision = watcher.batch.revision;
        try seeded(&watcher, io);
        try expect.equal(revision, watcher.batch.revision);
        try expect.equal(@as(usize, 0), f.seeding.count());
        try testing.expect(f.known.contains(.{ .id = id, .path = missed }));
        try testing.expect(f.known.contains(.{ .id = id, .path = kept }));
        try testing.expect(!f.known.contains(.{ .id = id, .path = gone }));
        try forgetEvents(&watcher, io);

        // What was made inside it goes, and is told.
        try tmp.dir.deleteFile(io, "sub/missed");
        try synthesize(gpa, stream, &.{.{ .path = missed, .flags = flag.item_created | flag.item_removed | flag.item_is_file }});
        try access.drain(f, io, &watcher.batch);
        try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
        try expectTold(&watcher, id, .removed, missed);
        try forgetEvents(&watcher, io);

        // What was removed inside it comes again, with something in it.
        try tmp.dir.createDirPath(io, "sub/gone");
        try tmp.dir.writeFile(io, .{ .sub_path = "sub/gone/inside", .data = "x" });
        try synthesize(gpa, stream, &.{.{ .path = gone, .flags = flag.item_created | flag.item_is_dir }});
        try access.drain(f, io, &watcher.batch);
        try expectTold(&watcher, id, .created, gone);
        try expectTold(&watcher, id, .created, inside);
        try expect.equal(@as(usize, 2), watcher.batch.events.items.len);
    };
}

test "a change made while the walk after a loss is under way is told" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    for ([_][]const u8{ "sub/gone", "sub/goes" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const gone = try std.Io.Dir.path.join(gpa, &.{ root, "sub", "gone" });
    defer gpa.free(gone);
    const goes = try std.Io.Dir.path.join(gpa, &.{ root, "sub", "goes" });
    defer gpa.free(goes);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true });
    try seeded(&watcher, io);
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;
    stopDeliveries(f, stream);
    try tmp.dir.deleteFile(io, "sub/gone");
    try lose(gpa, f, stream, .by_system, root);
    try access.drain(f, io, &watcher.batch);
    // One directory of the walk, the root, is listed by a poll.
    f.seed_slice_dirs = 1;
    try expect.equal(@as(usize, 1), (try watcher.poll(io, ms(0))).len);
    try expect.equal(@as(usize, 1), f.seeding.count());

    // Removed inside the loss, and made again before the walk comes to it.
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/gone", .data = "again" });
    try tmp.dir.deleteFile(io, "sub/goes");
    try synthesize(gpa, stream, &.{
        .{ .path = gone, .flags = flag.item_created | flag.item_is_file },
        .{ .path = goes, .flags = flag.item_removed | flag.item_is_file },
    });
    try access.drain(f, io, &watcher.batch);
    try expectTold(&watcher, id, .created, gone);
    try expectTold(&watcher, id, .removed, goes);
    try seeded(&watcher, io);
    // The third is the loss, handed out above.
    try expect.equal(@as(usize, 3), watcher.batch.events.items.len);
    try testing.expect(f.known.contains(.{ .id = id, .path = gone }));
}

test "a watched file removed inside a loss is created when it is there again" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]Lost{ .by_system, .by_buffer }) |how| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "x" });
        const file = try tmp.dir.realPathFileAlloc(io, "file", gpa);
        defer gpa.free(file);
        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, file, .{});
        const f = &watcher.impl.fsevents;
        const stream = f.streams.get(id).?;
        stopDeliveries(f, stream);
        try tmp.dir.deleteFile(io, "file");
        try lose(gpa, f, stream, how, std.Io.Dir.path.dirname(file).?);
        try access.drain(f, io, &watcher.batch);
        try expect.equal(@as(usize, 0), f.seeding.count());
        try forgetEvents(&watcher, io);
        try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "again" });
        try synthesize(gpa, stream, &.{.{ .path = file, .flags = flag.item_created | flag.item_is_file }});
        try access.drain(f, io, &watcher.batch);
        try expectTold(&watcher, id, .created, file);
        try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
    }
}

test "a loss the system reports reads the entry counts again, so the budget holds after it" {
    // Three folders made and counted; then the count set back to what it
    // would have been had their records been lost, and the loss said
    // the two ways it is said here -- by the system, through the
    // callback it calls, and by the delivery buffer when a delivery does
    // not fit. A count that is not read again stays three short for as
    // long as the watch lasts.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "sub");
    const sub = try std.Io.Dir.path.join(gpa, &.{ root, "sub" });
    defer gpa.free(sub);

    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents, .max_dir_entries = 3 });
    defer watcher.deinit(io);
    const tree = try wait.add(&watcher, io, root, .{ .recursive = true });
    try wait.drain(&watcher, io);
    const f = &watcher.impl.fsevents;

    for ([_][]const u8{ "sub/a", "sub/b", "sub/c" }) |name| try tmp.dir.createDirPath(io, name);
    var created: usize = 0;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(created >= 3)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (event.kind == .created) created += 1;
        }
    }
    if (created < 3) return wait.missed(&watcher);
    try expect.equal(@as(usize, 3), created);
    try wait.drain(&watcher, io);
    try expect.equal(@as(usize, 3), f.budget.count(sub).?);
    const root_count = f.budget.count(root).?;

    // Lost track at `sub`: its count is read again, and nothing above it.
    try f.budget.misread(sub, true, 0);
    try f.budget.misread(root, false, 5);
    try synthesize(gpa, f.streams.get(tree).?, &.{
        .{ .path = sub, .flags = flag.must_scan_sub_dirs | flag.user_dropped },
    });
    try expectOneOverflow(io, &watcher, tree, root, .directory);
    try expect.equal(@as(usize, 3), f.budget.count(sub).?);
    try expect.equal(root_count + 5, f.budget.count(root).?);
    try f.budget.misread(root, false, 0);

    // So the fourth is past it, and the watch is told.
    try tmp.dir.createDirPath(io, "sub/d");
    var overflowed = false;
    pace.end();
    pace = try .start(&watcher);
    while (try pace.until(overflowed)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (event.kind == .overflow and event.id == tree) overflowed = true;
        }
    }
    try wait.seen(&watcher, overflowed);
    // What is left of `sub/d` is read out before the next loss is made.
    try wait.drain(&watcher, io);

    // A delivery that did not fit: every watch lost it, so every count
    // is read again.
    try f.budget.misread(sub, true, 0);
    {
        {
            var held = f.sink.delivery.acquire();
            defer held.deinit();
            held.value().overflowed = true;
        }
        access.signal(f.sink);
    }
    try expectOneOverflow(io, &watcher, tree, root, .directory);
    try expect.equal(@as(usize, 4), f.budget.count(sub).?);
}

/// No delivery of the system's from here on: the stream stopped, the
/// delivery it may be making waited out on its serial queue, and what it
/// left thrown away. What a test drains after this is what it delivered.
fn stopDeliveries(f: *FsEvents, stream: anytype) void {
    f.core_services.FSEventStreamStop(stream.ref);
    std.c.dispatch.sync_f(f.queue, null, settled);
    {
        var held = f.sink.delivery.acquire();
        defer held.deinit();
        held.value().len = 0;
        held.value().overflowed = false;
    }
    access.emptyArrival(f);
}

test "a file remade under an excluded name and renamed over a watched one is reported" {
    // What was remembered at the excluded name is the file before it was
    // remade, so the two halves are not taken for one rename. The half at
    // the watched name, on which the system keeps an old creation, still
    // says that another file is there.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    for ([_][]const u8{ "next.new", "saved.txt" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "one" });
    const next = try std.Io.Dir.path.join(gpa, &.{ root, "next.new" });
    defer gpa.free(next);
    const saved = try std.Io.Dir.path.join(gpa, &.{ root, "saved.txt" });
    defer gpa.free(saved);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .filter = .{ .only = &.{"*.txt"} } });
    try seeded(&watcher, io);
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;
    stopDeliveries(f, stream);
    try testing.expect(f.known.contains(.{ .id = id, .path = next }));

    try tmp.dir.deleteFile(io, "next.new");
    try tmp.dir.writeFile(io, .{ .sub_path = "next.new", .data = "two" });
    try tmp.dir.rename("next.new", tmp.dir, "saved.txt", io);
    try synthesize(gpa, stream, &.{
        .{ .path = next, .flags = flag.item_created | flag.item_removed | flag.item_renamed },
        .{ .path = saved, .flags = flag.item_created | flag.item_renamed },
    });
    try access.drain(f, io, &watcher.batch);
    try access.resolveHeld(f, io, &watcher.batch);

    try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
    try expect.equal(lookout.Kind.created, watcher.batch.events.items[0].kind);
    try testing.expectEqualStrings(saved, watcher.batch.events.items[0].path);
}

test "a rename whose halves arrive in two deliveries is one rename" {
    // FSEvents puts both halves of a rename in one delivery unless a
    // burst is long enough to split them, and then the old name ends one
    // delivery and the new name starts the next. A burst long enough to
    // do that is also long enough for fseventsd, on a busy machine, to
    // drop part of it -- it did in 13 of 20 runs beside a build -- so a
    // real burst cannot be told to split and cannot be told not to drop.
    // The split is made here instead: every pair across two deliveries,
    // made through the callback the system calls and each drained on its
    // own, as a burst that split every one of its pairs would be. The
    // renames are real, so the file system answers which name is there
    // exactly as it would; the stream is stopped first, so what is
    // drained is only what this test delivered.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const pairs = 100;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var before: [pairs][]u8 = undefined;
    var after: [pairs][]u8 = undefined;
    for (0..pairs) |i| {
        var name: [32]u8 = undefined;
        before[i] = try std.Io.Dir.path.join(gpa, &.{ root, std.mem.print(&name, "before-{d}.txt", .{i}) catch unreachable });
        after[i] = try std.Io.Dir.path.join(gpa, &.{ root, std.mem.print(&name, "after-{d}.txt", .{i}) catch unreachable });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = before[i], .data = "x" });
    }
    defer for (before, after) |b, a| {
        gpa.free(b);
        gpa.free(a);
    };

    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{});
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;

    stopDeliveries(f, stream);

    for (before, after) |b, a| try Io.Dir.renameAbsolute(b, a, io);

    const renamed = flag.item_renamed;
    try synthesize(gpa, stream, &.{.{ .path = before[0], .flags = renamed }});
    try access.drain(f, io, &watcher.batch);
    for (1..pairs) |i| {
        try synthesize(gpa, stream, &.{
            .{ .path = after[i - 1], .flags = renamed },
            .{ .path = before[i], .flags = renamed },
        });
        try access.drain(f, io, &watcher.batch);
    }
    try synthesize(gpa, stream, &.{.{ .path = after[pairs - 1], .flags = renamed }});
    try access.drain(f, io, &watcher.batch);
    try access.resolveHeld(f, io, &watcher.batch);

    // Every pair one `renamed`, from its old name to its new one, and
    // nothing else.
    try expect.equal(@as(usize, pairs), watcher.batch.events.items.len);
    for (watcher.batch.events.items, 0..) |event, i| {
        try expect.equal(lookout.Kind.renamed, event.kind);
        try testing.expectEqualStrings(after[i], event.path);
        try testing.expectEqualStrings(before[i], event.from.?);
    }
}

/// Stands in for fseventsd when a stream is asked for what its window holds
/// back: counts the times, and delivers at each what `brings` has for it. One
/// that is `silent` answers when `heard` is signaled, or after ten seconds.
const Asked = struct {
    var table: CoreServices = undefined;
    var stream: *FsEvents.Stream = undefined;
    var brings: []const []const access.Synthetic = &.{};
    var silent: ?std.c.dispatch.semaphore_t = null;
    var times: aegis.Atomic(Times) = .init(.fromRaw(0));
    var answered: aegis.Atomic(Times) = .init(.fromRaw(0));

    const Times = aegis.units.Count(Asked, u32);

    fn stand(f: *FsEvents, of: *FsEvents.Stream, answers: []const []const access.Synthetic) void {
        stopDeliveries(f, of);
        table = f.core_services.*;
        table.FSEventStreamFlushAsync = flush;
        stream = of;
        brings = answers;
        silent = null;
        times = .init(.fromRaw(0));
        answered = .init(.fromRaw(0));
        of.core_services = &table;
    }

    fn flush(_: CoreServices.FsEventStreamRef) callconv(.c) u64 {
        const time = times.fetchAddWrapping(.fromRaw(1), .monotonic).raw();
        if (silent) |heard| _ = std.c.dispatch.semaphore_wait(heard, std.c.dispatch.time(.NOW, 10 * std.time.ns_per_s));
        defer _ = answered.fetchAddWrapping(.fromRaw(1), .release);
        if (time >= brings.len or brings[time].len == 0) return 0;
        synthesize(std.testing.allocator, stream, brings[time]) catch |err| std.debug.panic("no delivery: {t}", .{err});
        return table.FSEventsGetCurrentEventId();
    }
};

test "the half of a rename the system holds back is asked for, and the rename is one" {
    // The first delivery after a quiet moment ends between the two names, and
    // the next would come when the stream's window is over: here never.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]u32{ 1, 2 }) |at| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "before", .data = "x" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const before = try std.Io.Dir.path.join(gpa, &.{ root, "before" });
        defer gpa.free(before);
        const after = try std.Io.Dir.path.join(gpa, &.{ root, "after" });
        defer gpa.free(after);
        const made = try std.Io.Dir.path.join(gpa, &.{ root, "made" });
        defer gpa.free(made);

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{});
        try seeded(&watcher, io);
        const f = &watcher.impl.fsevents;
        const stream = f.streams.get(id).?;
        // What comes with the partner is told after it, as ever.
        const partner: []const access.Synthetic = &.{
            .{ .path = after, .flags = flag.item_renamed },
            .{ .path = made, .flags = flag.item_created },
        };
        Asked.stand(f, stream, if (at == 1) &.{partner} else &.{ &.{}, partner });
        try tmp.dir.rename("before", tmp.dir, "after", io);
        try tmp.dir.writeFile(io, .{ .sub_path = "made", .data = "x" });
        try synthesize(gpa, stream, &.{.{ .path = before, .flags = flag.item_renamed }});

        const events = try watcher.poll(io, ms(500));
        try expect.equal(@as(usize, 2), events.len);
        try expect.equal(lookout.Kind.renamed, events[0].kind);
        try testing.expectEqualStrings(before, events[0].from.?);
        try testing.expectEqualStrings(after, events[0].path);
        try expect.equal(lookout.Kind.created, events[1].kind);
        try testing.expectEqualStrings(made, events[1].path);
        try expect.equal(at, Asked.times.load(.monotonic).raw());
    }
}

test "files moved out of the watch are removed when the whole wait is over, and all of a delivery ask for their other halves together" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const names = [_][]const u8{ "a", "b", "c", "d" };
    var out: [names.len]access.Synthetic = undefined;
    var filled: usize = 0;
    defer for (out[0..filled]) |item| gpa.free(item.path);
    for (names) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
        out[filled] = .{ .path = try std.Io.Dir.path.join(gpa, &.{ root, name }), .flags = flag.item_renamed };
        filled += 1;
    }

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents, .latency = .zero });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{});
    try seeded(&watcher, io);
    const f = &watcher.impl.fsevents;
    Asked.stand(f, f.streams.get(id).?, &.{});
    for (names) |name| try tmp.dir.rename(name, outside.dir, name, io);
    try synthesize(gpa, f.streams.get(id).?, &out);

    const start: std.Io.Timestamp = .now(io, .awake);
    const events = try watcher.poll(io, ms(500));
    // Both answers say at once that nothing more is queued, and neither ends
    // the wait: fseventsd can still be about to read the other half.
    try expect.equal(true, start.durationTo(.now(io, .awake)).toMilliseconds() >= 50);
    try expect.equal(@as(usize, names.len), events.len);
    for (events, out) |event, item| {
        try expect.equal(lookout.Kind.removed, event.kind);
        try testing.expectEqualStrings(item.path, event.path);
    }
    try expect.equal(@as(u32, 2), Asked.times.load(.monotonic).raw());
}

test "a system that does not answer for the other half of a rename holds up no poll" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "gone", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const gone = try std.Io.Dir.path.join(gpa, &.{ root, "gone" });
    defer gpa.free(gone);

    const heard = std.c.dispatch.semaphore_create(0) orelse return error.SystemResources;
    defer std.c.dispatch.release(heard.as_object());
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{});
    try seeded(&watcher, io);
    const f = &watcher.impl.fsevents;
    Asked.stand(f, f.streams.get(id).?, &.{});
    Asked.silent = heard;
    // Before the watcher ends, which waits for the answer.
    defer _ = std.c.dispatch.semaphore_signal(heard);
    try tmp.dir.rename("gone", outside.dir, "gone", io);
    try synthesize(gpa, f.streams.get(id).?, &.{.{ .path = gone, .flags = flag.item_renamed }});

    const events = try watcher.poll(io, ms(500));
    try expect.equal(@as(u32, 0), Asked.answered.load(.acquire).raw());
    try expect.equal(@as(usize, 1), events.len);
    try expect.equal(lookout.Kind.removed, events[0].kind);
    try testing.expectEqualStrings(gone, events[0].path);
}

test "what a delivery brings between the halves of a rename is told in its place" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    // Another change in between; another rename, whole; another file moved
    // out, which takes the one place a watch has for a half.
    for ([_]enum { change, rename, half }{ .change, .rename, .half }) |between| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var outside = testing.tmpDir(.{});
        defer outside.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "before", .data = "x" });
        try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "x" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const before = try std.Io.Dir.path.join(gpa, &.{ root, "before" });
        defer gpa.free(before);
        const after = try std.Io.Dir.path.join(gpa, &.{ root, "after" });
        defer gpa.free(after);
        const other = try std.Io.Dir.path.join(gpa, &.{ root, "other" });
        defer gpa.free(other);
        const another = try std.Io.Dir.path.join(gpa, &.{ root, "another" });
        defer gpa.free(another);

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{});
        try seeded(&watcher, io);
        const f = &watcher.impl.fsevents;
        const stream = f.streams.get(id).?;
        Asked.stand(f, stream, &.{
            switch (between) {
                .change => &.{.{ .path = other, .flags = flag.item_modified }},
                .rename => &.{ .{ .path = other, .flags = flag.item_renamed }, .{ .path = another, .flags = flag.item_renamed } },
                .half => &.{.{ .path = other, .flags = flag.item_renamed }},
            },
            &.{.{ .path = after, .flags = flag.item_renamed }},
        });
        try tmp.dir.rename("before", tmp.dir, "after", io);
        switch (between) {
            .change => try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "more" }),
            .rename => try tmp.dir.rename("other", tmp.dir, "another", io),
            .half => try tmp.dir.rename("other", outside.dir, "other", io),
        }
        try synthesize(gpa, stream, &.{.{ .path = before, .flags = flag.item_renamed }});

        const events = try watcher.poll(io, ms(500));
        const Told = struct { kind: lookout.Kind, path: []const u8, from: ?[]const u8 = null };
        const told: []const Told = switch (between) {
            .change => &.{
                .{ .kind = .modified, .path = other },
                .{ .kind = .renamed, .path = after, .from = before },
            },
            .rename => &.{
                .{ .kind = .renamed, .path = another, .from = other },
                .{ .kind = .renamed, .path = after, .from = before },
            },
            .half => &.{
                .{ .kind = .removed, .path = before },
                .{ .kind = .removed, .path = other },
                .{ .kind = .created, .path = after },
            },
        };
        try expect.equal(told.len, events.len);
        for (told, events) |want, event| {
            try expect.equal(want.kind, event.kind);
            try testing.expectEqualStrings(want.path, event.path);
            try expect.equal(want.from == null, event.from == null);
            if (want.from) |from| try testing.expectEqualStrings(from, event.from.?);
        }
    }
}

test "a half held is told before what comes after it at its name or above it" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    // The directory moved out is made again, with a file in it: `removed` of a
    // name that is there says to read it again, and the file is in what is
    // read. Or a file is moved out of the directory, which is renamed then:
    // told after that, the removal would name a path the reader has no more.
    for ([_]bool{ true, false }) |made_again| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var outside = testing.tmpDir(.{});
        defer outside.cleanup();
        try tmp.dir.createDirPath(io, "dir");
        try tmp.dir.writeFile(io, .{ .sub_path = "dir/file", .data = "x" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const dir = try std.Io.Dir.path.join(gpa, &.{ root, "dir" });
        defer gpa.free(dir);
        const file = try std.Io.Dir.path.join(gpa, &.{ dir, "file" });
        defer gpa.free(file);
        const moved = try std.Io.Dir.path.join(gpa, &.{ root, "moved" });
        defer gpa.free(moved);
        const made = try std.Io.Dir.path.join(gpa, &.{ dir, "made" });
        defer gpa.free(made);

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{ .recursive = true });
        try seeded(&watcher, io);
        const f = &watcher.impl.fsevents;
        const stream = f.streams.get(id).?;
        const renamed_dir = flag.item_renamed | flag.item_is_dir;
        Asked.stand(f, stream, if (made_again)
            &.{&.{.{ .path = made, .flags = flag.item_created }}}
        else
            &.{&.{ .{ .path = dir, .flags = renamed_dir }, .{ .path = moved, .flags = renamed_dir } }});
        if (made_again) {
            try tmp.dir.rename("dir", outside.dir, "dir", io);
            try tmp.dir.createDirPath(io, "dir");
            try tmp.dir.writeFile(io, .{ .sub_path = "dir/made", .data = "x" });
            // Held as it is where the name was looked at before it was made again.
            try access.hold(f, io, &watcher.batch, .{ .id = id, .path = dir, .flags = renamed_dir, .event = stream.cursor });
        } else {
            try tmp.dir.rename("dir/file", outside.dir, "file", io);
            try tmp.dir.rename("dir", tmp.dir, "moved", io);
            try synthesize(gpa, stream, &.{.{ .path = file, .flags = flag.item_renamed }});
        }

        const events = try watcher.poll(io, ms(500));
        try expect.equal(@as(usize, if (made_again) 1 else 2), events.len);
        try expect.equal(lookout.Kind.removed, events[0].kind);
        try testing.expectEqualStrings(if (made_again) dir else file, events[0].path);
        if (made_again) {
            try testing.expect(f.known.contains(.{ .id = id, .path = made }));
        } else {
            try expect.equal(lookout.Kind.renamed, events[1].kind);
            try testing.expectEqualStrings(dir, events[1].from.?);
            try testing.expectEqualStrings(moved, events[1].path);
        }
    }
}

test "a rename that changes only a name's case is one rename" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    if (identity.read(io, root).case_sensitive orelse true) return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{ .sub_path = "readme.md", .data = "one" });
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/page", .data = "one" });
    try outside.dir.writeFile(io, .{ .sub_path = "another", .data = "two" });
    var paths: [6][]u8 = undefined;
    var filled: usize = 0;
    defer for (paths[0..filled]) |path| gpa.free(path);
    for ([_][]const u8{ "readme.md", "README.md", "ReadMe.md", "docs", "Docs", "Docs/page" }) |name| {
        paths[filled] = try std.Io.Dir.path.join(gpa, &.{ root, name });
        filled += 1;
    }
    const lower, const upper, const mixed, const docs, const renamed_docs, const page = paths;

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true });
    try seeded(&watcher, io);
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;
    stopDeliveries(f, stream);

    try tmp.dir.rename("readme.md", tmp.dir, "README.md", io);
    try tmp.dir.rename("docs", tmp.dir, "Docs", io);
    const directory = flag.item_renamed | flag.item_is_dir;
    try synthesize(gpa, stream, &.{
        .{ .path = lower, .flags = flag.item_renamed },
        .{ .path = upper, .flags = flag.item_renamed },
        .{ .path = docs, .flags = directory },
        .{ .path = renamed_docs, .flags = directory },
    });
    try access.drain(f, io, &watcher.batch);
    try access.resolveHeld(f, io, &watcher.batch);
    try expect.equal(@as(usize, 2), watcher.batch.events.items.len);
    for (watcher.batch.events.items, [_][]const u8{ upper, renamed_docs }, [_][]const u8{ lower, docs }) |event, to, from| {
        try expect.equal(lookout.Kind.renamed, event.kind);
        try testing.expectEqualStrings(to, event.path);
        try testing.expectEqualStrings(from, event.from.?);
        try testing.expect(f.known.contains(.{ .id = id, .path = to }));
        try testing.expect(!f.known.contains(.{ .id = id, .path = from }));
    }
    try testing.expect(f.known.contains(.{ .id = id, .path = page }));

    // Its halves in two deliveries.
    watcher.batch.reset(gpa);
    try tmp.dir.rename("README.md", tmp.dir, "ReadMe.md", io);
    for ([_][]const u8{ upper, mixed }) |half| {
        try synthesize(gpa, stream, &.{.{ .path = half, .flags = flag.item_renamed }});
        try access.drain(f, io, &watcher.batch);
    }
    try access.resolveHeld(f, io, &watcher.batch);
    try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
    try expect.equal(lookout.Kind.renamed, watcher.batch.events.items[0].kind);
    try testing.expectEqualStrings(mixed, watcher.batch.events.items[0].path);
    try testing.expectEqualStrings(upper, watcher.batch.events.items[0].from.?);

    // The file moved out and another moved in under its name in another case.
    watcher.batch.reset(gpa);
    try tmp.dir.rename("ReadMe.md", outside.dir, "ReadMe.md", io);
    try outside.dir.rename("another", tmp.dir, "readme.md", io);
    try synthesize(gpa, stream, &.{
        .{ .path = mixed, .flags = flag.item_renamed },
        .{ .path = lower, .flags = flag.item_renamed },
    });
    try access.drain(f, io, &watcher.batch);
    try access.resolveHeld(f, io, &watcher.batch);
    try testing.expect(watcher.batch.events.items.len != 0);
    for (watcher.batch.events.items) |event| try testing.expect(event.kind != .renamed);
}

test "files moved in and out in one delivery are each looked at a fixed number of times" {
    // No two of these halves are one rename, so each is held against every
    // other: what is looked at doubles with the files, and not with every
    // two of them.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var looks: [2]u64 = undefined;
    for ([_]usize{ 16, 32 }, &looks) |files, *count| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var outside = testing.tmpDir(.{});
        defer outside.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        var name: [32]u8 = undefined;
        for (0..files) |i| {
            try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&name, "left-{d}", .{i}), .data = "x" });
            try outside.dir.writeFile(io, .{ .sub_path = try std.mem.print(&name, "came-{d}", .{i}), .data = "x" });
        }

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{});
        try seeded(&watcher, io);
        const f = &watcher.impl.fsevents;
        const stream = f.streams.get(id).?;
        stopDeliveries(f, stream);

        for (0..files) |i| {
            const left = try std.mem.print(&name, "left-{d}", .{i});
            try tmp.dir.rename(left, outside.dir, left, io);
            const out = try std.Io.Dir.path.join(gpa, &.{ root, left });
            defer gpa.free(out);
            const came = try std.mem.print(&name, "came-{d}", .{i});
            try outside.dir.rename(came, tmp.dir, came, io);
            const in = try std.Io.Dir.path.join(gpa, &.{ root, came });
            defer gpa.free(in);
            try synthesize(gpa, stream, &.{
                .{ .path = out, .flags = flag.item_renamed },
                .{ .path = in, .flags = flag.item_renamed },
            });
        }
        const counting = try shakedown.FaultIo.init(gpa, io, .{});
        defer counting.deinit();
        try access.drain(f, counting.io(), &watcher.batch);
        try access.resolveHeld(f, counting.io(), &watcher.batch);
        count.* = counting.count(.dirStatFile);

        try expect.equal(2 * files, watcher.batch.events.items.len);
        for (watcher.batch.events.items) |event| {
            const left = std.mem.startsWith(u8, std.Io.Dir.path.basename(event.path), "left-");
            try expect.equal(if (left) lookout.Kind.removed else lookout.Kind.created, event.kind);
        }
    }
    try testing.expect(looks[0] > 0);
    try testing.expect(looks[1] <= 2 * looks[0]);
}

test "a file deleted since the watch began is looked at once" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const files = 16;
    var name: [32]u8 = undefined;
    for (0..files) |i| try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&name, "{d}", .{i}), .data = "x" });

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{});
    try seeded(&watcher, io);
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;
    stopDeliveries(f, stream);
    for (0..files) |i| {
        const file = try std.mem.print(&name, "{d}", .{i});
        try tmp.dir.deleteFile(io, file);
        const path = try std.Io.Dir.path.join(gpa, &.{ root, file });
        defer gpa.free(path);
        try synthesize(gpa, stream, &.{.{ .path = path, .flags = flag.item_removed }});
    }
    const counting = try shakedown.FaultIo.init(gpa, io, .{});
    defer counting.deinit();
    try access.drain(f, counting.io(), &watcher.batch);
    try expect.equal(@as(usize, files), counting.count(.dirStatFile));
    try expect.equal(@as(usize, files), watcher.batch.events.items.len);
    for (watcher.batch.events.items) |event| try expect.equal(lookout.Kind.removed, event.kind);
}

test "a directory that is gone leaves no entry count behind" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const dirs = 8;
    var name: [32]u8 = undefined;
    for (0..dirs) |i| try tmp.dir.createDirPath(io, try std.mem.print(&name, "seeded-{d}/in", .{i}));

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true });
    try seeded(&watcher, io);
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;
    stopDeliveries(f, stream);
    try expect.equal(@as(usize, 1 + 2 * dirs), f.budget.counts.count());

    // Those there when the watch was added, and those made since.
    for ([_][]const u8{ "seeded", "made" }) |kind| {
        for (0..dirs) |i| {
            const dir = try std.mem.print(&name, "{s}-{d}", .{ kind, i });
            const path = try std.Io.Dir.path.join(gpa, &.{ root, dir });
            defer gpa.free(path);
            if (std.mem.eql(u8, kind, "made")) {
                try tmp.dir.createDirPath(io, dir);
                try synthesize(gpa, stream, &.{.{ .path = path, .flags = flag.item_created | flag.item_is_dir }});
                try access.drain(f, io, &watcher.batch);
                try expect.equal(@as(usize, 2), f.budget.counts.count());
            }
            try tmp.dir.deleteTree(io, dir);
            try synthesize(gpa, stream, &.{.{ .path = path, .flags = flag.item_removed | flag.item_is_dir }});
            try access.drain(f, io, &watcher.batch);
        }
        try expect.equal(@as(usize, 1), f.budget.counts.count());
        try expect.equal(@as(?usize, 0), f.budget.count(root));
    }
}

test "the entry budget is one directory's, with every creation delivered" {
    // The FSEvents half of the claim in src/testing/gaps_test.zig ("the entry
    // budget is one directory's, not a whole recursive watch's"): twelve
    // directories of a hundred and fifty creations under a budget of 512
    // are twelve directories inside it. Made live, the burst is one
    // fseventsd may drop part of on a busy machine -- it said
    // `MustScanSubDirs` with `UserDropped` in 4 of 10 runs beside sixteen
    // busy processes -- and lookout then rightly reports an overflow that
    // is the system's and not the budget's. So the creations are real and
    // their records are made here, through the callback the system calls,
    // with the stream stopped first: what is drained is every creation
    // and nothing the system lost.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const dirs = 12;
    const files = 150;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    for (0..dirs) |d| {
        var name: [16]u8 = undefined;
        try tmp.dir.createDirPath(io, std.mem.print(&name, "d{d}", .{d}) catch unreachable);
    }

    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents, .max_dir_entries = 512 });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true });
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;

    stopDeliveries(f, stream);

    // Each directory's creations in deliveries of their own, drained as
    // they go, as the live test drains them.
    for (0..dirs) |d| {
        for (0..files) |i| {
            var name: [32]u8 = undefined;
            const sub_path = std.mem.print(&name, "d{d}/f{d}.txt", .{ d, i }) catch unreachable;
            try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "x" });
            const full = try std.Io.Dir.path.join(gpa, &.{ root, sub_path });
            defer gpa.free(full);
            try synthesize(gpa, stream, &.{.{ .path = full, .flags = flag.item_created | flag.item_modified }});
        }
        try access.drain(f, io, &watcher.batch);
    }

    var created: usize = 0;
    var overflow: usize = 0;
    for (watcher.batch.events.items) |event| switch (event.kind) {
        .created => created += 1,
        .overflow => overflow += 1,
        else => {},
    };
    try expect.equal(@as(usize, 0), overflow);
    try expect.equal(@as(usize, dirs * files), created);
    for (0..dirs) |d| {
        var name: [16]u8 = undefined;
        const dir = try std.Io.Dir.path.join(gpa, &.{ root, std.mem.print(&name, "d{d}", .{d}) catch unreachable });
        defer gpa.free(dir);
        try expect.equal(@as(usize, files), f.budget.count(dir).?);
    }
}

test "a poll that expires before the replay begins is not the end of it" {
    // The persisted path baseline reports the real deletion before the
    // system has delivered anything. Neither a quiet poll nor HistoryDone
    // changes that answer, and the late replay cannot report it twice.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "gone.txt", .data = "one" });

    var token: []u8 = undefined;
    defer gpa.free(token);
    {
        var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        const first = try wait.add(&watcher, io, root, .{ .recursive = true });
        // Taken before the deletion, and holding nothing unread.
        stopDeliveries(&watcher.impl.fsevents, watcher.impl.fsevents.streams.get(first).?);
        var checkpoint = (try seededCheckpoint(&watcher, io, gpa)).?;
        defer checkpoint.deinit();
        token = try checkpoint.token(gpa);
    }

    try tmp.dir.deleteFile(io, "gone.txt");
    const deleted = try std.Io.Dir.path.join(gpa, &.{ root, "gone.txt" });
    defer gpa.free(deleted);

    var clock: shakedown.Clock = .init(io, .{});
    const clocked = clock.io();
    var checkpoint = try lookout.Checkpoint.parse(gpa, token);
    defer checkpoint.deinit();
    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{
        .backend = .fsevents,
        .checkpoint = checkpoint,
        .latency = .fromMilliseconds(0),
    });
    defer watcher.deinit(clocked);
    const id = try wait.add(&watcher, clocked, root, .{ .recursive = true });
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;

    stopDeliveries(f, stream);

    // The boundary: a wait before the stream has said anything.
    const initial = try watcher.poll(clocked, ms(0));
    try expect.equal(@as(usize, 1), initial.len);
    try expect.equal(lookout.Kind.removed, initial[0].kind);
    try testing.expectEqualStrings(deleted, initial[0].path);
    // The sentinel, alone in its delivery: nothing happened to a path.
    try synthesize(gpa, stream, &.{.{ .path = root, .flags = flag.history_done }});
    try expect.equal(@as(usize, 0), (try watcher.poll(clocked, ms(0))).len);
    try testing.expect(stream.replayed != null);
    // The tail, live after the sentinel.
    try synthesize(gpa, stream, &.{.{ .path = deleted, .flags = flag.item_created | flag.item_removed }});
    const events = try watcher.poll(clocked, ms(0));
    try expect.equal(@as(usize, 0), events.len);
}

test "a deletion numbered after the checkpoint marker is reported exactly once however late" {
    // Reuse the real checkpoint/deletion and stopped callback fixture from
    // the rejected marker-barrier experiment. The clock advances fifteen
    // seconds and the deletion is numbered after the checkpoint and sentinel.
    // Only the persisted baseline can establish that this path was known.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "gone.txt", .data = "one" });

    var token: []u8 = undefined;
    defer gpa.free(token);
    {
        var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        const first = try wait.add(&watcher, io, root, .{ .recursive = true });
        // Taken before the deletion, and holding nothing unread.
        stopDeliveries(&watcher.impl.fsevents, watcher.impl.fsevents.streams.get(first).?);
        var checkpoint = (try seededCheckpoint(&watcher, io, gpa)).?;
        defer checkpoint.deinit();
        token = try checkpoint.token(gpa);
    }

    try tmp.dir.deleteFile(io, "gone.txt");
    const deleted = try std.Io.Dir.path.join(gpa, &.{ root, "gone.txt" });
    defer gpa.free(deleted);

    var clock: shakedown.Clock = .init(io, .{});
    const clocked = clock.io();
    var checkpoint = try lookout.Checkpoint.parse(gpa, token);
    defer checkpoint.deinit();
    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{
        .backend = .fsevents,
        .checkpoint = checkpoint,
        .latency = .fromMilliseconds(0),
    });
    defer watcher.deinit(clocked);
    const id = try wait.add(&watcher, clocked, root, .{ .recursive = true });
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;

    stopDeliveries(f, stream);

    // The boundary: a wait before the stream has said anything.
    const initial = try watcher.poll(clocked, ms(0));
    try expect.equal(@as(usize, 1), initial.len);
    try expect.equal(lookout.Kind.removed, initial[0].kind);
    try testing.expectEqualStrings(deleted, initial[0].path);
    // The sentinel, alone in its delivery: nothing happened to a path.
    try synthesize(gpa, stream, &.{.{ .path = root, .flags = flag.history_done }});
    try expect.equal(@as(usize, 0), (try watcher.poll(clocked, ms(0))).len);
    try testing.expect(stream.replayed != null);
    // Numbered after the checkpoint and sentinel, delivered well beyond the
    // former one-second replay window. No id-space barrier can bound it.
    const marker_at = stream.cursor + 1_000;
    clock.advance(.fromSeconds(15));
    // The tail, live after the sentinel.
    try synthesize(gpa, stream, &.{.{ .path = deleted, .flags = flag.item_created | flag.item_removed, .event = marker_at + 1 }});
    const events = try watcher.poll(clocked, ms(0));
    try expect.equal(@as(usize, 0), events.len);
    try synthesize(gpa, stream, &.{.{ .path = deleted, .flags = flag.item_removed, .event = marker_at + 2 }});
    try expect.equal(@as(usize, 0), (try watcher.poll(clocked, ms(0))).len);
}

test "checkpoints preserve independent cursors and unread stream records" {
    const io = std.testing.io;
    if (!lookout.supported(.fsevents)) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var watcher = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    try tmp.dir.createDirPath(std.testing.io, "first");
    try tmp.dir.createDirPath(std.testing.io, "second");
    const first = try tmp.dir.realPathFileAlloc(std.testing.io, "first", gpa);
    defer gpa.free(first);
    const second = try tmp.dir.realPathFileAlloc(std.testing.io, "second", gpa);
    defer gpa.free(second);
    const a = try wait.add(&watcher, io, first, .{});
    const b = try wait.add(&watcher, io, second, .{});
    const backend = &watcher.impl.fsevents;
    backend.streams.get(a).?.cursor = 101;
    backend.streams.get(b).?.cursor = 202;
    // Unread callbacks cannot affect either saved cursor.
    {
        var held = backend.sink.delivery.acquire();
        defer held.deinit();
        access.append(held.value(), a, flag.item_modified, 303, first);
    }
    var checkpoint = (try seededCheckpoint(&watcher, io, gpa)).?;
    defer checkpoint.deinit();
    try expect.equal(@as(u64, 101), checkpoint.state.value.watches[0].cursor);
    try expect.equal(@as(u64, 202), checkpoint.state.value.watches[1].cursor);
    var resumed = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = checkpoint });
    defer resumed.deinit(io);
    // Registration order does not determine which cursor belongs to it.
    const rb = try wait.add(&resumed, io, second, .{});
    const ra = try wait.add(&resumed, io, first, .{});
    try expect.equal(@as(u64, 101), resumed.impl.fsevents.streams.get(ra).?.cursor);
    try expect.equal(@as(u64, 202), resumed.impl.fsevents.streams.get(rb).?.cursor);
}

test "a checkpoint refuses a different volume or FSEvents log before restoring changes" {
    const io = std.testing.io;
    const testing = std.testing;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var watcher = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{});
    try expect.equal(watcher.impl.fsevents.streams.get(id).?.volume.device, watcher.impl.fsevents.core_services.FSEventStreamGetDeviceBeingWatched(watcher.impl.fsevents.streams.get(id).?.ref));
    try watcher.batch.deferChange(gpa, io, id, root, .modified, null, .directory);
    var saved = (try seededCheckpoint(&watcher, io, gpa)).?;
    defer saved.deinit();
    for ([_]bool{ true, false }) |volume| {
        var changed = try checkpoint_format.copy(gpa, saved.state.value);
        defer changed.deinit();
        const watches = @constCast(changed.value.watches);
        if (volume) watches[0].identity.volume[0] ^= 1 else watches[0].identity.log[0] ^= 1;
        var resumed = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = .{ .state = changed } });
        defer resumed.deinit(io);
        try expect.failure(error.InvalidCheckpoint, wait.add(&resumed, io, root, .{}));
        try expect.equal(@as(usize, 0), resumed.impl.fsevents.streams.count());
        try expect.equal(@as(usize, 0), resumed.batch.held.count());
        try testing.expect(!resumed.impl.fsevents.resume_used[0]);
    }
}

test "a checkpoint is unavailable without an unchanged persistent log" {
    const io = std.testing.io;
    const testing = std.testing;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var watcher = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{});
    const stream = watcher.impl.fsevents.streams.get(id).?;
    const original = stream.volume.identity;
    defer stream.volume.identity = original;
    try watcher.batch.deferChange(gpa, io, id, root, .modified, null, .directory);
    stream.volume.identity = null;
    try expect.equal(@as(?Checkpoint, null), try watcher.checkpoint(gpa));
    stream.volume.identity = original;
    stream.volume.identity.?.log[0] ^= 1;
    try expect.equal(@as(?Checkpoint, null), try watcher.checkpoint(gpa));
}

test "a recursive mount keeps live coverage and refuses a single-device checkpoint" {
    const io = std.testing.io;
    const testing = std.testing;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var watcher = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents, .latency = .fromMilliseconds(0) });
    defer watcher.deinit(io);
    const mounted = try std.Io.Dir.path.join(gpa, &.{ root, "mounted" });
    defer gpa.free(mounted);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true });
    const backend = &watcher.impl.fsevents;
    try synthesize(gpa, backend.streams.get(id).?, &.{.{ .path = mounted, .flags = 0x40 }});
    try access.drain(backend, io, &watcher.batch);
    try expect.equal(@as(i32, 0), backend.core_services.FSEventStreamGetDeviceBeingWatched(backend.streams.get(id).?.ref));
    try expect.equal(@as(?Checkpoint, null), try watcher.checkpoint(gpa));
    try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
    try expect.equal(lookout.Kind.overflow, watcher.batch.events.items[0].kind);
    try testing.expectEqualStrings(root, watcher.batch.events.items[0].path);
    _ = try watcher.poll(io, ms(0));
    const wanted = try std.Io.Dir.path.join(gpa, &.{ root, "live" });
    defer gpa.free(wanted);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "live", .data = "x" });
    var saw = false;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(saw)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (std.mem.eql(u8, event.path, wanted) and event.kind == .created) saw = true;
        }
    }
    try wait.seen(&watcher, saw);
}

test "a volume mounted or unmounted below a recursive watch is a loss there, each time" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "first", "second", "beside" }) |name| try tmp.dir.createDirPath(io, name);
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const first = try std.Io.Dir.path.join(gpa, &.{ root, "first" });
    defer gpa.free(first);
    const second = try std.Io.Dir.path.join(gpa, &.{ root, "second" });
    defer gpa.free(second);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true });
    try seeded(&watcher, io);
    const f = &watcher.impl.fsevents;
    stopDeliveries(f, f.streams.get(id).?);
    try synthesize(gpa, f.streams.get(id).?, &.{.{ .path = first, .flags = flag.mount }});
    try access.drain(f, io, &watcher.batch);
    // The stream of the whole host has the tree walked behind it, once.
    const stream = f.streams.get(id).?;
    try testing.expect(!stream.persistent);
    try expect.equal(@as(usize, 1), f.seeding.count());
    try seeded(&watcher, io);
    try testing.expect(f.streams.get(id).? == stream);
    stopDeliveries(f, stream);
    try forgetEvents(&watcher, io);

    // The records as the system sends them, with nothing beside them. What a
    // volume shows or hides has none: it is a file here.
    const told = [_]struct { at: []const u8, flags: u32, shown: ?[]const u8, hidden: ?[]const u8 }{
        .{ .at = second, .flags = flag.mount, .shown = "second/on it", .hidden = null },
        .{ .at = second, .flags = flag.unmount, .shown = null, .hidden = "second/on it" },
        .{ .at = first, .flags = flag.unmount, .shown = "first/under it", .hidden = null },
    };
    for (told) |change| {
        if (change.shown) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
        if (change.hidden) |name| try tmp.dir.deleteFile(io, name);
        try synthesize(gpa, stream, &.{.{ .path = change.at, .flags = change.flags }});
        try access.drain(f, io, &watcher.batch);
        try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
        try expectTold(&watcher, id, .overflow, root);
        try seeded(&watcher, io);
        const path = try std.Io.Dir.path.join(gpa, &.{ root, change.shown orelse change.hidden.? });
        defer gpa.free(path);
        try expect.equal(change.shown != null, f.known.contains(.{ .id = id, .path = path }));
        try testing.expect(f.streams.get(id).? == stream);
        try forgetEvents(&watcher, io);
    }
}

test "a change to the ignore files of a watch that is over is let go by" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true, .filter = .{ .ignore_files = .{} } });
    try wait.drain(&watcher, io);
    // As when its volume goes: `lookAtMounts`.
    watcher.impl.fsevents.remove(io, id);
    watcher.table.getPtr(id).?.ignore.?.state.changed = true;
    try expect.equal(@as(usize, 0), (try watcher.poll(io, ms(0))).len);
    watcher.remove(io, id);
}

/// A disk image of the test's own, in its own directory. `deinit` detaches it,
/// by the device that attaching it gave, whether or not the test came that far.
const Image = struct {
    file: []const u8,
    device: ?[]const u8 = null,
    /// Where it is mounted: the caller's, for as long as it is.
    at: []const u8 = "",

    fn init(gpa: std.mem.Allocator, io: Io, dir: []const u8, name: []const u8) !Image {
        const file = try std.Io.Dir.path.join(gpa, &.{ dir, name });
        errdefer gpa.free(file);
        // The system refuses one now and then, while it is busy with another.
        for (0..5) |_| {
            if (run(gpa, io, &.{ "/usr/bin/hdiutil", "create", "-size", "4m", "-fs", "HFS+", "-volname", name, "-quiet", file })) |said| {
                gpa.free(said);
                return .{ .file = file };
            } else |err| if (err != error.CommandFailed and err != error.DeviceBusy) return err;
            try io.sleep(ms(200).duration.raw, .awake);
        }
        return error.CommandFailed;
    }

    fn attach(image: *Image, gpa: std.mem.Allocator, io: Io, at: []const u8) !void {
        const said = try run(gpa, io, &.{ "/usr/bin/hdiutil", "attach", "-nobrowse", "-noverify", "-mountpoint", at, image.file });
        defer gpa.free(said);
        var words = std.mem.tokenizeAny(u8, said, " \t\n");
        while (words.next()) |word| if (std.mem.startsWith(u8, word, "/dev/disk")) {
            image.device = try gpa.dupe(u8, word);
            image.at = at;
            return;
        };
        return error.NoDevice;
    }

    /// Not forced: whoever has something open on it is in the way. If that is
    /// this process, the watcher or the test keeps what it should not, and it
    /// fails at once. If not, it is the system, which looks into a volume that
    /// was just mounted, and is done with it in a while. A volume that asks
    /// Spotlight to stay away (`.metadata_never_index`) can say so only once
    /// it is mounted, and to nobody else who looks.
    fn detach(image: *Image, gpa: std.mem.Allocator, io: Io) !void {
        const device = image.device.?;
        const start: Io.Timestamp = .now(io, .awake);
        while (true) {
            if (run(gpa, io, &.{ "/usr/bin/hdiutil", "detach", device })) |said| {
                gpa.free(said);
                break;
            } else |err| {
                // It can go after the command stopped waiting for it to.
                if (!try identity.exists(io, device)) break;
                if (err != error.DeviceBusy) return err;
            }
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (try heldHere(io, image.at, &buffer)) |path| {
                std.debug.print("this process has {s} open\n", .{path});
                return error.HeldByThisProcess;
            }
            if (start.durationTo(.now(io, .awake)).toMilliseconds() > 10_000) return error.DeviceBusy;
            try io.sleep(ms(200).duration.raw, .awake);
        }
        gpa.free(device);
        image.device = null;
    }

    fn deinit(image: *Image, gpa: std.mem.Allocator, io: Io) void {
        if (image.device) |device| {
            if (run(gpa, io, &.{ "/usr/bin/hdiutil", "detach", "-force", device })) |said| gpa.free(said) else |err| std.debug.print("{s} was not detached: {t}\n", .{ device, err });
            gpa.free(device);
        }
        gpa.free(image.file);
    }

    /// The path of something this process has open on the volume mounted at
    /// `at`, or null where it has nothing, or nothing is mounted there.
    fn heldHere(io: Io, at: []const u8, buffer: *[std.Io.Dir.max_path_bytes]u8) !?[]const u8 {
        const volume = try deviceOf(io, at);
        if (volume == try deviceOf(io, std.Io.Dir.path.dirname(at).?)) return null;
        var descriptors = try std.Io.Dir.openDirAbsolute(io, "/dev/fd", .{ .iterate = true });
        defer descriptors.close(io);
        var it = descriptors.iterate();
        while (try it.next(io)) |entry| {
            const fd = std.fmt.parseInt(std.c.fd_t, entry.name, 10) catch |err| switch (err) {
                // No descriptor is called that.
                error.InvalidCharacter, error.Overflow => continue,
            };
            var stat: std.c.Stat = undefined;
            if (std.c.fstat(fd, &stat) != 0 or stat.dev != volume) continue;
            buffer.* = @splat(0);
            if (std.c.fcntl(fd, std.c.F.GETPATH, buffer) != 0) return "something without a name";
            return std.mem.sliceTo(buffer, 0);
        }
        return null;
    }

    /// The device of the volume that the directory `path` is on.
    fn deviceOf(io: Io, path: []const u8) !std.c.dev_t {
        var dir = try std.Io.Dir.openDirAbsolute(io, path, .{});
        defer dir.close(io);
        var stat: std.c.Stat = undefined;
        if (std.c.fstat(dir.handle, &stat) != 0) return error.Unexpected;
        return stat.dev;
    }

    /// What the command answers. Its words and its status are printed where it
    /// fails; `error.DeviceBusy` is hdiutil's status for a volume in use.
    fn run(gpa: std.mem.Allocator, io: Io, argv: []const []const u8) ![]u8 {
        const result = try std.process.run(gpa, io, .{ .argv = argv });
        defer gpa.free(result.stderr);
        if (result.term == .exited and result.term.exited == 0) return result.stdout;
        defer gpa.free(result.stdout);
        std.debug.print("{s} {s}: {any}\n{s}{s}", .{ argv[0], argv[1], result.term, result.stdout, result.stderr });
        const busy = @backingInt(std.c.E.BUSY);
        return if (result.term == .exited and result.term.exited == busy) error.DeviceBusy else error.CommandFailed;
    }
};

/// Polls until `id` hears `kind` at `path`, and fails on whatever else is told.
fn expectNext(watcher: *lookout.Watcher, io: Io, id: WatchId, kind: lookout.Kind, path: []const u8) !void {
    var told = false;
    var pace: wait.Pace = try .start(watcher);
    defer pace.end();
    while (try pace.until(told)) for (try pace.poll(io, ms(100))) |event| {
        errdefer std.debug.print("told {t} at {s}\n", .{ event.kind, event.path });
        try expect.equal(id, event.id);
        try expect.equal(kind, event.kind);
        try std.testing.expectEqualStrings(path, event.path);
        told = true;
    };
    try wait.seen(watcher, told);
}

/// Fails if anything is told within some tenths of a second.
fn expectNothing(watcher: *lookout.Watcher, io: Io) !void {
    for (0..4) |_| for (try watcher.poll(io, ms(100))) |event| {
        std.debug.print("told {t} at {s}\n", .{ event.kind, event.path });
        return error.TestUnexpectedResult;
    };
}

test "a volume that comes or goes is told by the watches it means something to, and by no other" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "tree/at", "tree/left out", "flat/at", "beside/dir", "place", "cover" }) |name| try tmp.dir.createDirPath(io, name);
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var first: Image = try .init(gpa, io, root, "one.dmg");
    defer first.deinit(gpa, io);
    var second: Image = try .init(gpa, io, root, "two.dmg");
    defer second.deinit(gpa, io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const at = struct {
        fn at(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
            return std.Io.Dir.path.join(a, &.{ dir, name });
        }
    }.at;
    const a = arena.allocator();
    const tree = try at(a, root, "tree");
    const place = try at(a, root, "place");
    const cover = try at(a, root, "cover");

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents, .latency = .fromMilliseconds(0) });
    defer watcher.deinit(io);
    const f = &watcher.impl.fsevents;
    const deep = try wait.add(&watcher, io, tree, .{ .recursive = true, .filter = .{ .ignore = &.{"left out"} } });
    // One that does not go into the mount point, and one that has none.
    const flat = try wait.add(&watcher, io, try at(a, root, "flat"), .{});
    const beside = try wait.add(&watcher, io, try at(a, root, "beside"), .{ .recursive = true });
    const covered = try wait.add(&watcher, io, cover, .{ .recursive = true });
    try wait.drain(&watcher, io);
    const streams = [_]*FsEvents.Stream{ f.streams.get(deep).?, f.streams.get(flat).?, f.streams.get(beside).? };

    // Mounted where nobody looks: no word, and every stream is the one it was.
    for ([_][]const u8{ "tree/left out", "flat/at", "place" }) |name| {
        try first.attach(gpa, io, try at(a, root, name));
        try expectNothing(&watcher, io);
        try first.detach(gpa, io);
        try expectNothing(&watcher, io);
    }
    for ([_]WatchId{ deep, flat, beside }, streams) |id, stream| try testing.expect(f.streams.get(id).? == stream);

    // Mounted in the tree, and what is on it is watched from then on.
    try first.attach(gpa, io, try at(a, tree, "at"));
    try expectNext(&watcher, io, deep, .overflow, tree);
    try wait.drain(&watcher, io);
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/at/on it", .data = "x" });
    try expectNext(&watcher, io, deep, .created, try at(a, tree, "at/on it"));
    try wait.drain(&watcher, io);
    try first.detach(gpa, io);
    try expectNext(&watcher, io, deep, .overflow, tree);
    try wait.drain(&watcher, io);

    // Mounted over a watched folder: what is watched is not there now.
    try first.attach(gpa, io, cover);
    try expectNext(&watcher, io, covered, .removed, cover);
    try expectNothing(&watcher, io);
    try expect.equal(@as(?*FsEvents.Stream, null), f.streams.get(covered));
    try first.detach(gpa, io);
    try expectNothing(&watcher, io);
    watcher.remove(io, deep);

    // The volume the watched paths are on is ejected, and nothing of the
    // watcher's is in its way. Another is there before anyone looks.
    try first.attach(gpa, io, place);
    try tmp.dir.createDirPath(io, "place/w");
    try tmp.dir.writeFile(io, .{ .sub_path = "place/w/file", .data = "x" });
    const own = try at(a, place, "w");
    const file = try at(a, own, "file");
    // What `Image.detach` knows this process to be in its way by.
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try testing.expect(try Image.heldHere(io, place, &buffer) == null);
    {
        const held = try tmp.dir.openFile(io, "place/w/file", .{});
        defer held.close(io);
        try testing.expectEqualStrings(file, (try Image.heldHere(io, place, &buffer)).?);
    }
    for ([_]bool{ false, true }) |taken| {
        const ids = [_]WatchId{
            try wait.add(&watcher, io, own, .{ .recursive = true }),
            try wait.add(&watcher, io, file, .{}),
            try wait.add(&watcher, io, place, .{}),
        };
        try wait.drain(&watcher, io);
        try first.detach(gpa, io);
        if (taken) try second.attach(gpa, io, place);
        var told: [3]usize = @splat(0);
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(told[0] != 0 and told[1] != 0 and told[2] != 0)) for (try pace.poll(io, ms(100))) |event| {
            try expect.equal(lookout.Kind.removed, event.kind);
            told[std.mem.findScalar(WatchId, &ids, event.id).?] += 1;
        };
        try expectNothing(&watcher, io);
        for (told) |times| try expect.equal(@as(usize, 1), times);
        for (ids) |id| watcher.remove(io, id);
        if (!taken) try first.attach(gpa, io, place);
    }
    try second.detach(gpa, io);
}

test "an absent pending root refuses a checkpoint from another volume" {
    const io = std.testing.io;
    const testing = std.testing;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    const absent = try std.Io.Dir.path.join(gpa, &.{ root, "absent" });
    defer gpa.free(absent);
    var watcher = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    _ = try wait.add(&watcher, io, absent, .{ .pending = true });
    var saved = (try seededCheckpoint(&watcher, io, gpa)).?;
    defer saved.deinit();
    @constCast(saved.state.value.watches)[0].identity.volume[0] ^= 1;
    var resumed = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = saved });
    defer resumed.deinit(io);
    try expect.failure(error.InvalidCheckpoint, wait.add(&resumed, io, absent, .{ .pending = true }));
    try expect.equal(@as(usize, 0), resumed.pending.items.len);
    try expect.equal(@as(usize, 0), resumed.table.count());
    try expect.equal(@as(usize, 0), resumed.impl.fsevents.streams.count());
}

test "a pending promotion rescans when its saved log identity is refused" {
    const io = std.testing.io;
    const testing = std.testing;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    const absent = try std.Io.Dir.path.join(gpa, &.{ root, "absent" });
    defer gpa.free(absent);
    var first = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents });
    defer first.deinit(io);
    _ = try wait.add(&first, io, absent, .{ .pending = true });
    var saved = (try seededCheckpoint(&first, io, gpa)).?;
    defer saved.deinit();
    var resumed = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = saved });
    defer resumed.deinit(io);
    const id = try wait.add(&resumed, io, absent, .{ .pending = true });
    const backend = &resumed.impl.fsevents;
    // An anchor that had not consumed its snapshot encounters a different
    // log when the requested path appears. Force that identity transition.
    backend.resume_used[0] = false;
    @constCast(backend.restarting.?.state.value.watches)[0].identity.log[0] ^= 1;
    try tmp.dir.createDirPath(testing.io, "absent");
    const events = try resumed.poll(io, ms(0));
    try expect.equal(@as(usize, 1), events.len);
    try expect.equal(lookout.Kind.overflow, events[0].kind);
    try expect.equal(id, events[0].id);
    try testing.expectEqualStrings(absent, events[0].path);
    try testing.expect(backend.resume_used[0]);
    _ = try resumed.poll(io, ms(0));
    try expect.equal(@as(usize, 0), resumed.pending.items.len);
    try testing.expect(backend.streams.contains(id));
}

test "fresh FSEvents replay reports no pre-add state or sibling paths" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "watched");
    try tmp.dir.writeFile(io, .{ .sub_path = "watched/old.txt", .data = "before" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sibling.txt", .data = "before" });
    const root = try tmp.dir.realPathFileAlloc(io, "watched", gpa);
    defer gpa.free(root);
    const old = try std.Io.Dir.path.join(gpa, &.{ root, "old.txt" });
    defer gpa.free(old);
    const wanted = try std.Io.Dir.path.join(gpa, &.{ root, "new.txt" });
    defer gpa.free(wanted);
    var watcher = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents, .latency = .fromMilliseconds(0) });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "watched/new.txt", .data = "after" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sibling.txt", .data = "after" });
    const stream = watcher.impl.fsevents.streams.get(id).?;
    var found = false;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.past(found)) {
        for (try pace.poll(io, ms(100))) |event| {
            try expect.equal(id, event.id);
            try testing.expect(path_cmp.within(root, event.path));
            try testing.expect(!path_cmp.eql(old, event.path));
            if (path_cmp.eql(wanted, event.path) and event.kind == .created) found = true;
        }
    }
    try testing.expect(found);
    // Every fresh stream now replays from a captured boundary. Its marker
    // is consumed even though this watch did not ask to resume a checkpoint.
    try testing.expect(stream.replayed != null);
    try testing.expect(!stream.resumed);
}

fn expectOneOverflow(io: Io, watcher: *lookout.Watcher, id: WatchId, root: []const u8, target: Target) !void {
    var overflows: usize = 0;
    var pace: wait.Pace = try .start(watcher);
    defer pace.end();
    while (try pace.until(overflows != 0)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (event.kind != .overflow) continue;
            try expect.equal(id, event.id);
            try std.testing.expectEqualStrings(root, event.path);
            try expect.equal(target, event.target);
            overflows += 1;
        }
    }
    if (overflows == 0) return wait.missed(watcher);
    try expect.equal(@as(usize, 1), overflows);
    while (true) {
        const events = try pace.poll(io, ms(200));
        if (events.len == 0) return;
        for (events) |event| try std.testing.expect(event.kind != .overflow);
    }
}

fn expectInitAllocationFailure(fail_index: usize) !void {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
    try expect.failure(error.OutOfMemory, lookout.Watcher.init(
        failing.allocator(),
        std.testing.io,
        .{ .backend = .fsevents },
    ));
}

test "FSEvents initialization preserves sink allocator failure" {
    try expectInitAllocationFailure(0);
}

test "FSEvents initialization preserves buffer allocator failure" {
    try expectInitAllocationFailure(1);
}

fn expectHeldRenameFailure(comptime transfer: enum { resolve, replace }) !void {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "old", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const old = try std.Io.Dir.path.join(testing.allocator, &.{ root, "old" });
    defer testing.allocator.free(old);
    var watcher = try lookout.Watcher.init(testing.allocator, std.testing.io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{});
    const backend = &watcher.impl.fsevents;
    try tmp.dir.deleteFile(testing.io, "old");
    const record: Record = .{ .id = id, .path = old, .flags = flag.item_renamed, .event = 1 };
    try access.hold(backend, io, &watcher.batch, record);
    const original = backend.streams.get(id).?.pairing.held.?.path.ptr;
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = if (transfer == .replace) 1 else 0 });
    backend.gpa = failing.allocator();
    defer backend.gpa = testing.allocator;
    const result = switch (transfer) {
        .resolve => access.resolveHeld(backend, io, &watcher.batch),
        .replace => access.hold(backend, io, &watcher.batch, record),
    };
    try expect.failure(error.OutOfMemory, result);
    const held = backend.streams.get(id).?.pairing.held;
    try testing.expect(held != null);
    try expect.equal(original, held.?.path.ptr);
    try testing.expectEqualStrings(old, held.?.path);
    // With replacement, equality by contents is not enough: the original
    // allocation must still be held and the incoming copy released.
    try expect.equal(failing.allocated_bytes, failing.freed_bytes);
    backend.gpa = testing.allocator;
    try access.resolveHeld(backend, io, &watcher.batch);
    try testing.expect(backend.streams.get(id).?.pairing.held == null);
    try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
    try expect.equal(lookout.Kind.removed, watcher.batch.events.items[0].kind);
}

test "a failed FSEvents held rename transfer keeps its path" {
    try expectHeldRenameFailure(.resolve);
}

test "a failed FSEvents held rename replacement keeps its path" {
    try expectHeldRenameFailure(.replace);
}

test "a failed FSEvents held rename rejoin keeps its path" {
    const testing = std.testing;
    const io = testing.io;
    var failures: usize = 0;
    while (true) : (failures += 1) {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "old", .data = "x" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        defer testing.allocator.free(root);
        const old = try std.Io.Dir.path.join(testing.allocator, &.{ root, "old" });
        defer testing.allocator.free(old);
        const new = try std.Io.Dir.path.join(testing.allocator, &.{ root, "new" });
        defer testing.allocator.free(new);
        var watcher = try lookout.Watcher.init(testing.allocator, io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{});
        const backend = &watcher.impl.fsevents;
        const stream = backend.streams.get(id).?;
        try tmp.dir.rename("old", tmp.dir, "new", io);
        try access.hold(backend, io, &watcher.batch, .{ .id = id, .path = old, .flags = flag.item_renamed, .event = 1 });
        const original = stream.pairing.held.?.path.ptr;

        var used = [_]bool{false};
        var pairable: access.Pairable = .{ .records = &.{.{ .id = id, .path = new, .flags = flag.item_renamed, .event = 2 }}, .used = &used };
        defer if (pairable.halves) |*made| made.deinit(testing.allocator);
        // Each allocation of the way in its turn, and then none.
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = failures });
        backend.gpa = failing.allocator();
        defer backend.gpa = testing.allocator;
        access.rejoin(backend, io, &watcher.batch, &pairable, .{ .f = backend, .io = io }) catch |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(original, stream.pairing.held.?.path.ptr);
            try testing.expectEqualStrings(old, stream.pairing.held.?.path);
            try testing.expect(!used[0]);
            continue;
        };
        try testing.expect(stream.pairing.held == null and used[0]);
        try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
        try expect.equal(lookout.Kind.renamed, watcher.batch.events.items[0].kind);
        break;
    }
    // Finding the partner allocates, and so does telling the rename.
    try testing.expect(failures > 1);
}

test "a recursive pending checkpoint resumes on its nonrecursive ancestor" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const absent = try std.Io.Dir.path.join(gpa, &.{ root, "pending" });
    defer gpa.free(absent);
    var first = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents });
    defer first.deinit(io);
    _ = try wait.add(&first, io, absent, .{ .pending = true, .recursive = true });
    var checkpoint = (try seededCheckpoint(&first, io, gpa)).?;
    defer checkpoint.deinit();
    var resumed = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = checkpoint });
    defer resumed.deinit(io);
    const id = try wait.add(&resumed, io, absent, .{ .pending = true, .recursive = true });
    try expect.equal(@as(usize, 1), resumed.pending.items.len);
    try tmp.dir.createDirPath(io, "pending/sub");
    _ = try resumed.poll(io, ms(0));
    try expect.equal(@as(usize, 0), resumed.pending.items.len);
    try expect.equal(id, resumed.table.keys()[0]);
    try testing.expect(resumed.table.values()[0].recursive);
}

test "checkpoint capture allocation does not grow with the remembered tree" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var bytes: [2]usize = undefined;
    for (0..2) |round| {
        if (round == 1) for (0..256) |i| {
            var name: [32]u8 = undefined;
            try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&name, "file-{d}", .{i}), .data = "" });
        };
        var watcher = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{ .recursive = true });
        var counting: std.testing.FailingAllocator = .init(gpa, .{});
        var saved = (try seededCheckpoint(&watcher, io, counting.allocator())).?;
        defer saved.deinit();
        bytes[round] = counting.allocated_bytes;
    }
    try expect.equal(bytes[0], bytes[1]);
}

test "a shared checkpoint token keeps its revision after the watch is removed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "kept", .data = "one" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var saved: lookout.Checkpoint = undefined;
    {
        var watcher = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{});
        saved = (try seededCheckpoint(&watcher, io, gpa)).?;
        watcher.remove(io, id);
        try tmp.dir.deleteFile(io, "kept");
    }
    defer saved.deinit();
    const token = try saved.token(gpa);
    defer gpa.free(token);
    var parsed = try lookout.Checkpoint.parse(gpa, token);
    defer parsed.deinit();
    try expect.equal(@as(usize, 2), parsed.state.value.watches[0].baseline.flat.len);
    var resumed = try lookout.Watcher.init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = saved, .latency = .fromMilliseconds(0) });
    defer resumed.deinit(io);
    const restored = try wait.add(&resumed, io, root, .{});
    stopDeliveries(&resumed.impl.fsevents, resumed.impl.fsevents.streams.get(restored).?);
    const events = try resumed.poll(io, ms(0));
    try expect.equal(@as(usize, 1), events.len);
    try expect.equal(lookout.Kind.removed, events[0].kind);
}

/// A checkpoint of one recursive watch on `root`, holding `changes` and
/// nothing unread, as a token.
fn tokenWith(gpa: std.mem.Allocator, io: Io, root: []const u8, filter: lookout.Filter, changes: []const checkpoint_format.Change) ![]u8 {
    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true, .filter = filter });
    stopDeliveries(&watcher.impl.fsevents, watcher.impl.fsevents.streams.get(id).?);
    for (changes) |change| {
        if (change.refusal) |why| {
            try watcher.batch.trouble(gpa, io, id, change.path, why, change.target);
        } else try watcher.batch.deferChange(gpa, io, id, change.path, change.kind, change.from, change.target);
    }
    var checkpoint = (try seededCheckpoint(&watcher, io, gpa)).?;
    defer checkpoint.deinit();
    return checkpoint.token(gpa);
}

test "a resumed checkpoint restores only the changes its watch reports" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const filter: lookout.Filter = .{ .ignore = &.{"*.tmp"} };
    const at = struct {
        fn join(a: std.mem.Allocator, r: []const u8, name: []const u8) ![]u8 {
            return std.Io.Dir.path.join(a, &.{ r, name });
        }
    }.join;
    const kept = try at(gpa, root, "kept.txt");
    defer gpa.free(kept);
    const excluded = try at(gpa, root, "x.tmp");
    defer gpa.free(excluded);
    const moved_in = try at(gpa, root, "in.txt");
    defer gpa.free(moved_in);
    const moved_out = try at(gpa, root, "out.txt");
    defer gpa.free(moved_out);
    const elsewhere = try at(gpa, std.Io.Dir.path.dirname(root).?, "elsewhere.txt");
    defer gpa.free(elsewhere);
    const refused = try at(gpa, root, "refused");
    defer gpa.free(refused);

    // What a token edited by hand, or written under a broader filter,
    // could carry: a path outside the watch, a path the filter excludes,
    // and renames with one side excluded.
    const token = try tokenWith(gpa, io, root, filter, &.{
        .{ .path = kept, .kind = .modified, .target = .file },
        .{ .path = excluded, .kind = .modified, .target = .file },
        .{ .path = elsewhere, .kind = .modified, .target = .file },
        .{ .path = moved_in, .kind = .renamed, .from = excluded, .target = .file },
        .{ .path = excluded, .kind = .renamed, .from = moved_out, .target = .file },
        .{ .path = refused, .kind = .unwatched, .target = .directory, .refusal = .access_denied },
    });
    defer gpa.free(token);

    var checkpoint = try lookout.Checkpoint.parse(gpa, token);
    defer checkpoint.deinit();
    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = checkpoint, .latency = .fromMilliseconds(0) });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true, .filter = filter });
    stopDeliveries(&watcher.impl.fsevents, watcher.impl.fsevents.streams.get(id).?);
    const events = try watcher.poll(io, ms(0));
    try expect.equal(@as(usize, 4), events.len);
    for (events) |event| {
        try testing.expect(event.from == null);
        if (path_cmp.eql(event.path, kept)) {
            try expect.equal(lookout.Kind.modified, event.kind);
        } else if (path_cmp.eql(event.path, moved_in)) {
            try expect.equal(lookout.Kind.created, event.kind);
        } else if (path_cmp.eql(event.path, moved_out)) {
            try expect.equal(lookout.Kind.removed, event.kind);
        } else if (path_cmp.eql(event.path, refused)) {
            try expect.equal(lookout.Kind.unwatched, event.kind);
            try expect.equal(@as(?lookout.Refusal, .access_denied), event.refusal);
        } else return error.TestUnexpectedResult;
    }
}

test "a checkpoint resumes only under the patterns it was taken with" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const token = try tokenWith(gpa, io, root, .{ .ignore = &.{"*.tmp"} }, &.{});
    defer gpa.free(token);

    for ([_]lookout.Filter{ .{}, .{ .ignore = &.{"*.log"} }, .{ .ignore = &.{"*.tmp"}, .only = &.{"*.zig"} } }) |other| {
        var checkpoint = try lookout.Checkpoint.parse(gpa, token);
        defer checkpoint.deinit();
        var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = checkpoint });
        defer watcher.deinit(io);
        try expect.failure(error.InvalidCheckpoint, wait.add(&watcher, io, root, .{ .recursive = true, .filter = other }));
    }
    var checkpoint = try lookout.Checkpoint.parse(gpa, token);
    defer checkpoint.deinit();
    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = checkpoint });
    defer watcher.deinit(io);
    _ = try wait.add(&watcher, io, root, .{ .recursive = true, .filter = .{ .ignore = &.{"*.tmp"} } });
}

test "a token whose changes name a path through a dot component is refused" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const climbing = try std.Io.Dir.path.join(gpa, &.{ root, "..", "x" });
    defer gpa.free(climbing);
    const inside = try std.Io.Dir.path.join(gpa, &.{ root, "x" });
    defer gpa.free(inside);
    for ([_]checkpoint_format.Change{
        .{ .path = climbing, .kind = .modified, .target = .file },
        .{ .path = inside, .kind = .renamed, .from = climbing, .target = .file },
    }) |change| {
        const token = try tokenWith(gpa, io, root, .{}, &.{change});
        defer gpa.free(token);
        try expect.failure(error.InvalidCheckpoint, lookout.Checkpoint.parse(gpa, token));
    }
}

test "a path made while nobody watched is created when the log names it" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "old.txt", .data = "one" });
    const token = try tokenWith(gpa, io, root, .{}, &.{});
    defer gpa.free(token);
    try tmp.dir.writeFile(io, .{ .sub_path = "missed.txt", .data = "while away" });
    try tmp.dir.writeFile(io, .{ .sub_path = "old.txt", .data = "two" });
    const missed = try std.Io.Dir.path.join(gpa, &.{ root, "missed.txt" });
    defer gpa.free(missed);
    const old = try std.Io.Dir.path.join(gpa, &.{ root, "old.txt" });
    defer gpa.free(old);

    var checkpoint = try lookout.Checkpoint.parse(gpa, token);
    defer checkpoint.deinit();
    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents, .checkpoint = checkpoint, .latency = .fromMilliseconds(0) });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true });
    const stream = watcher.impl.fsevents.streams.get(id).?;
    stopDeliveries(&watcher.impl.fsevents, stream);
    try expect.equal(@as(usize, 0), (try watcher.poll(io, ms(0))).len);

    // The log read back: the walk that seeded the stream found the new
    // file, and the baseline in the token says it was not there.
    const both = flag.item_created | flag.item_modified;
    try synthesize(gpa, stream, &.{
        .{ .path = missed, .flags = both },
        .{ .path = old, .flags = flag.item_modified },
    });
    const replayed = try watcher.poll(io, ms(0));
    try expect.equal(@as(usize, 2), replayed.len);
    for (replayed) |event| {
        const expected: lookout.Kind = if (path_cmp.eql(event.path, missed)) .created else .modified;
        try expect.equal(expected, event.kind);
    }
    // Live, after the log: the file is one lookout knows.
    try synthesize(gpa, stream, &.{.{ .path = root, .flags = flag.history_done }});
    try expect.equal(@as(usize, 0), (try watcher.poll(io, ms(0))).len);
    try synthesize(gpa, stream, &.{.{ .path = missed, .flags = both }});
    const live = try watcher.poll(io, ms(0));
    try expect.equal(@as(usize, 1), live.len);
    try expect.equal(lookout.Kind.modified, live[0].kind);
}

test "a path made and removed while the log is read back is not left as made" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const token = try tokenWith(gpa, io, root, .{}, &.{});
    defer gpa.free(token);
    // One came and went while nobody watched, one goes once it is told.
    try tmp.dir.writeFile(io, .{ .sub_path = "goes", .data = "x" });
    const goes = try std.Io.Dir.path.join(gpa, &.{ root, "goes" });
    defer gpa.free(goes);
    const passed = try std.Io.Dir.path.join(gpa, &.{ root, "passed" });
    defer gpa.free(passed);

    var checkpoint = try lookout.Checkpoint.parse(gpa, token);
    defer checkpoint.deinit();
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .fsevents, .checkpoint = checkpoint, .latency = .fromMilliseconds(0) });
    defer watcher.deinit(io);
    const id = try wait.add(&watcher, io, root, .{ .recursive = true });
    const f = &watcher.impl.fsevents;
    const stream = f.streams.get(id).?;
    stopDeliveries(f, stream);
    try expect.equal(@as(usize, 0), (try watcher.poll(io, ms(0))).len);

    const made = flag.item_created | flag.item_is_file;
    const removed = flag.item_removed | flag.item_is_file;
    try synthesize(gpa, stream, &.{
        .{ .path = goes, .flags = made },
        .{ .path = passed, .flags = made },
        .{ .path = passed, .flags = removed },
    });
    // What came and went is told as gone, or not at all.
    var there = false;
    for (try watcher.poll(io, ms(0))) |event| {
        if (std.mem.eql(u8, event.path, goes) and event.kind == .created) there = true;
        if (std.mem.eql(u8, event.path, passed)) try expect.equal(lookout.Kind.removed, event.kind);
    }
    try testing.expect(there);
    // Ahead of the marker that the log is read back.
    try tmp.dir.deleteFile(io, "goes");
    try synthesize(gpa, stream, &.{.{ .path = goes, .flags = removed }});
    const events = try watcher.poll(io, ms(0));
    try expect.equal(@as(usize, 1), events.len);
    try expect.equal(lookout.Kind.removed, events[0].kind);
}

test "the polling thread never allocates while the delivery thread's lock is held" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .fsevents });
    defer watcher.deinit(io);
    const f = &watcher.impl.fsevents;
    var probe: LockProbe(@TypeOf(f.sink.delivery)) = .init(gpa, &f.sink.delivery);
    f.gpa = probe.allocator();
    defer f.gpa = gpa;
    const id: WatchId = .fromRaw(7);
    {
        var held = f.sink.delivery.acquire();
        defer held.deinit();
        for (0..64) |_| access.append(held.value(), id, flag.item_created, 1, "/not/watched/by/anyone");
    }
    // A copy of what is held, and a drain that moves it to staging: both
    // need room for what the delivery thread left, and neither may make it
    // while that thread waits.
    const copy = try f.copyHeld(f.gpa);
    defer f.gpa.free(copy.bytes);
    try testing.expect(copy.bytes.len > 0);
    try access.drain(f, io, &watcher.batch);
    try testing.expect(probe.calls() > 0);
    try expect.equal(@as(usize, 0), probe.underLock());
}
