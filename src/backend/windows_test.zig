//! Watcher integration scenarios for windows.
const std = @import("std");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const wait = @import("../testing/timeout.zig");
const windows = std.os.windows;
const lookout = @import("../lookout.zig");
const identity = @import("../identity.zig");
const ms = @import("../testing/timeout.zig").ms;
const Target = lookout.Target;
const records = @import("windows/records.zig");

const builtin = @import("builtin");

test "a read that completes with nothing is an overflow, and the watch reads on" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    // ReadDirectoryChangesW: "If the number of changes exceeds the
    // buffer size, the entire contents of the buffer are discarded, the
    // lpBytesReturned parameter contains zero": a read that ends having
    // transferred nothing. `overflowForTest` holds one in the kernel's
    // place, the one overflow signal a test can make: a burst the kernel
    // cannot hold between two reads is not something a test can order.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .windows });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{});
    try wait.drain(&watcher, io);
    const w = &watcher.impl.windows;

    // The read that is outstanding is taken back first, so that the
    // completion held stands in for it rather than beside it: a watch
    // re-armed while a read is still pending would have two reads on
    // one buffer, which is not a state the kernel ever puts it in.
    try w.overflowForTest(io, id);

    var overflows: usize = 0;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(overflows != 0)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (event.kind != .overflow) continue;
            try expect.equal(id, event.id);
            try testing.expectEqualStrings(root, event.path);
            try expect.equal(Target.directory, event.target);
            overflows += 1;
        }
    }
    if (overflows == 0) return wait.missed(&watcher);
    try expect.equal(@as(usize, 1), overflows);

    // Re-armed: the watch is still held, and the next change is read.
    try testing.expect(w.watches.contains(id));
    try tmp.dir.writeFile(io, .{ .sub_path = "after.txt", .data = "x" });
    const after = try std.Io.Dir.path.join(gpa, &.{ root, "after.txt" });
    defer gpa.free(after);
    var found = false;
    pace.end();
    pace = try .start(&watcher);
    while (try pace.until(found)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (event.kind == .created and std.mem.eql(u8, event.path, after)) found = true;
        }
    }
    try wait.seen(&watcher, found);
}

test "a watch refused its name or its next read for the moment is kept, said once, and asked again" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .windows });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{});
    try wait.drain(&watcher, io);
    const w = &watcher.impl.windows;

    const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirStatFile, .n = 1, .path = .{ .exact = root } } },
        .fault = .{ .fail = error.SystemResources },
        .times = 0,
    }} });
    defer fio.deinit();
    var overflows: usize = 0;
    for ([_][]const u8{ "one.txt", "two.txt" }) |name| {
        const made = try std.Io.Dir.path.join(gpa, &.{ root, name });
        defer gpa.free(made);
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
        var found = false;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(fio.io(), ms(200))) |event| {
                try testing.expect(event.kind != .unwatched and event.kind != .removed);
                if (event.kind == .overflow) overflows += 1;
                if (event.kind == .created and std.mem.eql(u8, event.path, made)) found = true;
            }
        }
        try wait.seen(&watcher, found);
    }
    try expect.equal(@as(usize, 1), overflows);
    try testing.expect(w.owes());
    wait.hurry(&watcher);
    _ = try watcher.poll(io, ms(0));
    try testing.expect(!w.owes());
    try wait.drain(&watcher, io);

    // A next read that was refused: the completion before it stays as it
    // was left, and is not taken before it is asked again.
    try w.overflowForTest(io, id);
    const watch = w.watches.get(id).?;
    watch.reported = true;
    watch.unarmed = true;
    try expect.equal(@as(usize, 0), (try watcher.poll(io, ms(0))).len);
    try testing.expect(watch.unarmed and watch.completion != null);
    wait.hurry(&watcher);
    _ = try watcher.poll(io, ms(0));
    try testing.expect(!w.owes());
    try testing.expect(watch.request.outstanding or watch.completion != null);
}

test "a watch with no filter never asks how a directory compares names, and one with a filter once a read" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_][]const []const u8{ &.{}, &.{"*.tmp"} }) |ignore| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .windows });
        defer watcher.deinit(io);
        _ = try watcher.add(io, root, .{ .filter = .{ .ignore = ignore } });
        try wait.drain(&watcher, io);
        const files = 40;
        for (0..files) |i| {
            var name: [16]u8 = undefined;
            try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&name, "{d}.txt", .{i}), .data = "x" });
        }
        var made: usize = 0;
        // What the watcher's own polls ask: the wait's control watcher asks
        // of its directory too, as it is added.
        var asked: usize = 0;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(made == files)) {
            const before = identity.test_access.reads;
            for (try pace.poll(io, ms(200))) |event| made += @intFromBool(event.kind == .created);
            asked += identity.test_access.reads - before;
        }
        try wait.seen(&watcher, made == files);
        // How many reads the changes came in is the system's to say; there
        // are at least two changes to a file, and one question was each's.
        if (ignore.len == 0) try expect.equal(@as(usize, 0), asked) else try testing.expect(asked < files);
    }
}

test "a lost read reads the entry counts again, so the budget holds after it" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    // Three creations, read and counted; then the count set back to what
    // it would have been had the kernel discarded them, which is what a
    // read it could not hold does ("the entire contents of the buffer
    // are discarded"). The completion that says so is posted by hand,
    // as above. A count that is not read again stays three short for as
    // long as the watch lasts.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .windows, .max_dir_entries = 3 });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{});
    try wait.drain(&watcher, io);
    const w = &watcher.impl.windows;

    for ([_][]const u8{ "a", "b", "c" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    }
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
    try w.budget.misread(root, true, 0);

    try w.overflowForTest(io, id);

    var overflowed = false;
    pace.end();
    pace = try .start(&watcher);
    while (try pace.until(overflowed)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (event.kind == .overflow) overflowed = true;
        }
    }
    try wait.seen(&watcher, overflowed);
    // Three entries: at the budget, as the folder is.
    try expect.equal(@as(usize, 3), w.budget.count(root).?);

    // So the fourth is past it, and the watch is told.
    try tmp.dir.writeFile(io, .{ .sub_path = "d", .data = "x" });
    overflowed = false;
    pace.end();
    pace = try .start(&watcher);
    while (try pace.until(overflowed)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (event.kind == .overflow and event.id == id and std.mem.eql(u8, event.path, root)) overflowed = true;
        }
    }
    try wait.seen(&watcher, overflowed);
}

test "allocation failure during delivery releases a removed Windows completion" {
    const io = std.testing.io;
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var watcher = try lookout.Watcher.init(failing.allocator(), std.testing.io, .{ .backend = .windows });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "change", .data = "x" });
    failing.fail_index = failing.alloc_index;
    try expect.failure(error.OutOfMemory, watcher.poll(io, ms(10_000)));
    failing.fail_index = std.math.maxInt(usize);
    // The packet has been taken and no replacement read is outstanding.
    // Removing it has no later completion to wait for before freeing it.
    watcher.remove(io, id);
    try testing.expect(watcher.impl.windows.retiring == null);
}

test "a next read refused with a code lookout has no name for ends the watch, and the code is told" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .windows });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{});
    try wait.drain(&watcher, io);
    const w = &watcher.impl.windows;

    // The read is taken back, and the next is asked of what is no
    // directory, which no wait mends and lookout has no name for.
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "x" });
    const file = try tmp.dir.openFile(io, "file", .{});
    try w.overflowForTest(io, id);
    const watch = w.watches.get(id).?;
    windows.CloseHandle(watch.handle);
    // The watch closes it.
    watch.handle = file.handle;
    const events = try watcher.poll(io, ms(0));
    try expect.equal(@as(usize, 1), events.len);
    try expect.equal(id, events[0].id);
    try expect.equal(lookout.Kind.unwatched, events[0].kind);
    try testing.expectEqualStrings(root, events[0].path);
    // An `NTSTATUS` whose severity is a failure.
    try expect.equal(@as(u32, 3), events[0].refusal.?.system.? >> 30);
    try expect.equal(@as(usize, 0), watcher.stats().registrations);
}

test "a watch whose reads keep ending does not hold up the one added after it" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "busy");
    try tmp.dir.createDirPath(io, "quiet");
    var ids: [2]lookout.WatchId = undefined;
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .windows });
    defer watcher.deinit(io);
    for ([_][]const u8{ "busy", "quiet" }, &ids) |name, *id| {
        const root = try tmp.dir.realPathFileAlloc(io, name, gpa);
        defer gpa.free(root);
        id.* = try watcher.add(io, root, .{});
    }
    try wait.drain(&watcher, io);
    const w = &watcher.impl.windows;
    w.turn = 0;
    // Both have a read that ended, and the first another by each poll.
    try w.overflowForTest(io, ids[1]);
    var quiet = false;
    for (0..2) |_| {
        try w.overflowForTest(io, ids[0]);
        for (try watcher.poll(io, ms(0))) |event| {
            if (event.id == ids[1]) quiet = true;
        }
    }
    try testing.expect(quiet);
}

test "a directory whose path is past the length Windows takes by default is watched, there or not yet" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]bool{ false, true }) |pending| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const part = "a-name-of-some-forty-characters-or-so-01";
        const deep = part ++ "/" ++ part ++ "/" ++ part ++ "/" ++ part ++ "/" ++ part ++ "/" ++ part ++ "/" ++ part;
        try tmp.dir.createDirPath(io, deep);
        const above = try tmp.dir.realPathFileAlloc(io, deep, gpa);
        defer gpa.free(above);
        try testing.expect(above.len > 260);
        const root = try std.Io.Dir.path.join(gpa, &.{ above, "watched" });
        defer gpa.free(root);
        const file = try std.Io.Dir.path.join(gpa, &.{ root, "made.txt" });
        defer gpa.free(file);

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .windows });
        defer watcher.deinit(io);
        if (!pending) try tmp.dir.createDirPath(io, deep ++ "/watched");
        _ = try watcher.add(io, root, .{ .pending = pending });
        if (pending) try tmp.dir.createDirPath(io, deep ++ "/watched");
        try wait.drain(&watcher, io);
        try tmp.dir.writeFile(io, .{ .sub_path = deep ++ "/watched/made.txt", .data = "x" });
        var found = false;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(found)) {
            for (try pace.poll(io, ms(200))) |event| {
                if (event.kind == .created and std.mem.eql(u8, event.path, file)) found = true;
            }
        }
        try wait.seen(&watcher, found);
    }
}

test "a watch on a file tells its removal once, and then that its directory went" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "in");
    try tmp.dir.writeFile(io, .{ .sub_path = "in/file", .data = "x" });
    const file = try tmp.dir.realPathFileAlloc(io, "in/file", gpa);
    defer gpa.free(file);
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .windows });
    defer watcher.deinit(io);
    _ = try watcher.add(io, file, .{});
    try wait.drain(&watcher, io);

    for ([_]lookout.Kind{ .removed, .unwatched }) |kind| {
        if (kind == .removed) try tmp.dir.deleteFile(io, "in/file") else try tmp.dir.deleteDir(io, "in");
        var said = false;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.past(said)) {
            for (try pace.poll(io, ms(200))) |event| {
                try testing.expectEqualStrings(file, event.path);
                try expect.equal(kind, event.kind);
                try expect.equal(Target.file, event.target);
                said = true;
            }
        }
        try wait.seen(&watcher, said);
    }
    try expect.equal(@as(usize, 0), watcher.stats().registrations);
}

test "a rename cut between two reads is one rename, also where the first read has another change" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "before", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .windows });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{});
    try wait.drain(&watcher, io);

    // The read that ends on the old name is made here. The rename itself is
    // the kernel's, which gives the new name to the read posted next.
    const watch = try watcher.impl.windows.takeBackForTest(io, id);
    try tmp.dir.rename("before", tmp.dir, "after", io);
    const layout: records.Layout = if (watch.extended != null) .extended else .plain;
    const first = records.encode(watch.buffer, layout, .{
        .action = records.Action.modified,
        .name = std.mem.sliceAsBytes(std.unicode.wtf8ToWtf16LeStringLiteral("other")),
    }, false);
    const second = records.encode(watch.buffer[first..], layout, .{
        .action = records.Action.renamed_old_name,
        .name = std.mem.sliceAsBytes(std.unicode.wtf8ToWtf16LeStringLiteral("before")),
    }, true);
    watch.completion = .{ .transferred = @intCast(first + second), .failure = null };

    var renamed = false;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(renamed)) {
        for (try pace.poll(io, ms(200))) |event| {
            try testing.expect(event.kind != .removed and event.kind != .created);
            if (event.kind != .renamed) continue;
            try testing.expectEqualStrings("before", std.Io.Dir.path.basename(event.from.?));
            try testing.expectEqualStrings("after", std.Io.Dir.path.basename(event.path));
            renamed = true;
        }
    }
    try wait.seen(&watcher, renamed);
}

test "a watch outlives the thread that added it" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .windows });
    defer watcher.deinit(io);
    const Adding = struct {
        fn run(w: *lookout.Watcher, path: []const u8, failed: *?anyerror) void {
            _ = w.add(std.testing.io, path, .{}) catch |err| {
                failed.* = err;
            };
        }
    };
    var failed: ?anyerror = null;
    const thread = try std.Thread.spawn(.{}, Adding.run, .{ &watcher, root, &failed });
    thread.join();
    if (failed) |err| return err;

    // The read that thread posted ended with it: what it may have held is
    // lost, and what comes after is not.
    try wait.drain(&watcher, io);
    try tmp.dir.writeFile(io, .{ .sub_path = "made", .data = "x" });
    var found = false;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(found)) {
        for (try pace.poll(io, ms(200))) |event| {
            try testing.expect(event.kind != .removed and event.kind != .unwatched);
            if (event.kind == .created) found = true;
        }
    }
    try wait.seen(&watcher, found);
}

test "a removed entry is told as what it was, and as unknown where the plain records are all there is" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]bool{ true, false }) |extended| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "dir");
        try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "x" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .windows });
        defer watcher.deinit(io);
        const w = &watcher.impl.windows;
        // The scratch directory is on NTFS, which writes them, on a system that has them.
        if (w.extended == null) return error.SkipZigTest;
        if (!extended) w.extended = null;
        _ = try watcher.add(io, root, .{});
        try wait.drain(&watcher, io);

        try tmp.dir.deleteDir(io, "dir");
        try tmp.dir.deleteFile(io, "file");
        var dir: ?Target = null;
        var file: ?Target = null;
        var pace: wait.Pace = try .start(&watcher);
        defer pace.end();
        while (try pace.until(dir != null and file != null)) {
            for (try pace.poll(io, ms(200))) |event| {
                if (event.kind != .removed) continue;
                const name = std.Io.Dir.path.basename(event.path);
                if (std.mem.eql(u8, name, "dir")) dir = event.target;
                if (std.mem.eql(u8, name, "file")) file = event.target;
            }
        }
        try wait.seen(&watcher, dir != null and file != null);
        try expect.equal(if (extended) Target.directory else .unknown, dir.?);
        try expect.equal(if (extended) Target.file else .unknown, file.?);
    }
}
