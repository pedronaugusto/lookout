//! Watcher integration scenarios for inotify.
const std = @import("std");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const wait = @import("../testing/timeout.zig");
const posix = std.posix;
const linux = std.os.linux;
const lookout = @import("../lookout.zig");
const ms = @import("../testing/timeout.zig").ms;
const records = @import("inotify/records.zig");
const Target = lookout.Target;
const Inotify = @import("Inotify.zig");
const read_buffer_len = 8192;

test "the kernel's queue overflow record is an overflow against every watch" {
    // inotify(7): "IN_Q_OVERFLOW: Event queue overflowed (wd is -1 for
    // this event)", and of max_queued_events: "Events in excess of this
    // limit are dropped, but an IN_Q_OVERFLOW event is always
    // generated." The record is written here the way the kernel writes
    // it and read back through the decoder a real read goes through,
    // so that what is asserted is the whole path from the bytes to the
    // batch. src/testing/gaps_test.zig fills a real queue past the limit.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    const file = try std.Io.Dir.path.join(gpa, &.{ root, "a.txt" });
    defer gpa.free(file);

    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const dir = try watcher.add(io, root, .{ .recursive = true });
    const single = try watcher.add(io, file, .{});
    try wait.drain(&watcher, io);

    var bytes: [records.header_len]u8 = undefined;
    const len = records.encode(&bytes, .{ .wd = -1, .mask = linux.IN.Q_OVERFLOW, .cookie = 0, .name = null });
    var it = records.iterate(bytes[0..len]);
    _ = (try it.next()).?;
    try expect.equal(@as(?records.Record, null), try it.next());

    // Straight into the batch the next poll returns, which is where a
    // read puts it.
    const n = &watcher.impl.inotify;
    try Inotify.test_access.handleRead(n, io, bytes[0..len], &watcher.batch);

    var dir_overflows: usize = 0;
    var file_overflows: usize = 0;
    for (watcher.batch.events.items) |event| {
        try expect.equal(lookout.Kind.overflow, event.kind);
        if (event.id == dir) {
            try testing.expectEqualStrings(root, event.path);
            try expect.equal(Target.directory, event.target);
            dir_overflows += 1;
        } else {
            try expect.equal(single, event.id);
            try testing.expectEqualStrings(file, event.path);
            try expect.equal(Target.file, event.target);
            file_overflows += 1;
        }
    }
    try expect.equal(@as(usize, 1), dir_overflows);
    try expect.equal(@as(usize, 1), file_overflows);

    // And nothing about the watches themselves changed: the next write
    // is reported to both.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one and two" });
    var saw_dir = false;
    var saw_file = false;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(saw_dir and saw_file)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (event.kind != .modified or !std.mem.eql(u8, event.path, file)) continue;
            if (event.id == dir) saw_dir = true;
            if (event.id == single) saw_file = true;
        }
    }
    if (!(saw_dir and saw_file)) return wait.missed(&watcher);
    try testing.expect(saw_dir);
    try testing.expect(saw_file);
}

/// Loses every record on the watcher's queue the way an overflowing queue
/// does: they are gone, and one that says so is read in their place.
fn loseQueue(watcher: *lookout.Watcher, io: std.Io) !void {
    const n = &watcher.impl.inotify;
    // inotify queues an event as the call that caused it returns, so
    // whatever the test did is all there to be lost.
    var scratch: [read_buffer_len]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        const len = posix.read(n.ifd, &scratch) catch |err| switch (err) {
            error.WouldBlock => break,
            else => return err,
        };
        if (len == 0) break;
    }
    try feed(watcher, io, -1, linux.IN.Q_OVERFLOW);
}

/// Has the backend read one record that names no entry.
fn feed(watcher: *lookout.Watcher, io: std.Io, wd: i32, mask: u32) !void {
    var bytes: [records.header_len]u8 = undefined;
    const len = records.encode(&bytes, .{ .wd = wd, .mask = mask, .cookie = 0, .name = null });
    try Inotify.test_access.handleRead(&watcher.impl.inotify, io, bytes[0..len], &watcher.batch);
}

test "a queue overflow reads the entry counts again, so the budget holds after it" {
    // Three creations the kernel queues and nobody reads: taken off the
    // queue here and thrown away, which is what an overflowing queue
    // does to the events it has no room for, and then the record that
    // says so, written the way the kernel writes it. The count the
    // budget kept knew nothing of the three, and a count that is not
    // read again stays three short for as long as the watch lasts.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .inotify, .max_dir_entries = 3 });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{});
    try wait.drain(&watcher, io);
    const n = &watcher.impl.inotify;

    for ([_][]const u8{ "a", "b", "c" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    }
    try loseQueue(&watcher, io);
    try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
    try expect.equal(lookout.Kind.overflow, watcher.batch.events.items[0].kind);
    // Three entries: at the budget, as the folder is.
    try expect.equal(@as(usize, 3), n.budget.count(root).?);

    // So the fourth is past it, and the watch is told.
    _ = try watcher.poll(io, ms(0));
    try tmp.dir.writeFile(io, .{ .sub_path = "d", .data = "x" });
    var overflowed = false;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(overflowed)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (event.kind == .overflow and event.id == id and std.mem.eql(u8, event.path, root)) overflowed = true;
        }
    }
    try wait.seen(&watcher, overflowed);
}

test "a watch on a file keeps no count keyed by the file" {
    // The kernel reports a watched file's own changes on the file's
    // watch, with no name: the file was taken for a directory, and a
    // count of nothing was kept under its path for as long as the watch
    // lasted.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const file = try std.Io.Dir.path.join(gpa, &.{ root, "file" });
    defer gpa.free(file);

    var watcher: lookout.Watcher = try .init(gpa, std.testing.io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, file, .{});
    try wait.drain(&watcher, io);
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "y" });
    var modified = false;
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(modified)) {
        for (try pace.poll(io, ms(200))) |event| {
            if (event.kind == .modified and event.id == id) modified = true;
        }
    }
    try wait.seen(&watcher, modified);
    try testing.expect(watcher.impl.inotify.budget.count(file) == null);
}

/// `root` and the names below it, joined. The caller owns the result.
fn below(root: []const u8, sub_path: []const u8) ![]u8 {
    return std.Io.Dir.path.join(std.testing.allocator, &.{ root, sub_path });
}

/// One event a test waits for.
const Wanted = struct {
    id: lookout.WatchId,
    kind: lookout.Kind,
    path: []const u8,
    from: ?[]const u8 = null,
    seen: bool = false,

    fn matches(w: *const Wanted, event: lookout.Event) bool {
        if (event.id != w.id or event.kind != w.kind or !std.mem.eql(u8, event.path, w.path)) return false;
        const from = w.from orelse return event.from == null;
        return std.mem.eql(u8, from, event.from orelse return false);
    }
};

/// Polls until every one of `wanted` was reported and the watcher is past
/// it, and fails on an event that is none of them and does not name one of
/// `beside`.
fn expectOnly(watcher: *lookout.Watcher, wanted: []Wanted, beside: []const []const u8) !void {
    const io = std.testing.io;
    var pace: wait.Pace = try .start(watcher);
    defer pace.end();
    while (try pace.past(allSeen(wanted))) {
        next: for (try pace.poll(io, ms(20))) |event| {
            for (wanted) |*want| {
                if (!want.matches(event)) continue;
                want.seen = true;
                continue :next;
            }
            for (beside) |path| if (std.mem.eql(u8, event.path, path)) continue :next;
            std.debug.print("unexpected: {t} {s} (from {s})\n", .{ event.kind, event.path, event.from orelse "nothing" });
            return error.UnexpectedEvent;
        }
    }
    try wait.seen(watcher, allSeen(wanted));
}

/// Fails unless the watcher's batch, which a record fed to the backend
/// (`feed`) goes straight into, holds `wanted` and nothing else.
fn expectBatch(watcher: *const lookout.Watcher, wanted: []const Wanted) !void {
    const events = watcher.batch.events.items;
    try expect.equal(wanted.len, events.len);
    for (wanted) |want| {
        for (events) |event| {
            if (want.matches(event)) break;
        } else return error.EventNotPushed;
    }
}

fn allSeen(wanted: []const Wanted) bool {
    for (wanted) |want| if (!want.seen) return false;
    return true;
}

test "a recursive watch whose root is moved stops whole" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "w/sub/deeper");
    const watched = try below(root, "w");
    defer gpa.free(watched);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, watched, .{ .recursive = true });
    try wait.drain(&watcher, io);
    try expect.equal(@as(usize, 3), watcher.stats().registrations);

    try tmp.dir.rename("w", tmp.dir, "x", io);
    var moved = [_]Wanted{.{ .id = id, .kind = .renamed, .path = watched }};
    try expectOnly(&watcher, &moved, &.{});
    try expect.equal(@as(usize, 0), watcher.stats().registrations);

    // What is below it now is somebody else's, and so is a new directory
    // under the old name, whatever filter the watch is given.
    try tmp.dir.writeFile(io, .{ .sub_path = "x/sub/deeper/a.txt", .data = "one" });
    try tmp.dir.createDirPath(io, "w/new");
    try watcher.refilter(io, id, .{});
    try expect.equal(@as(usize, 0), watcher.stats().registrations);
    try tmp.dir.writeFile(io, .{ .sub_path = "w/new/a.txt", .data = "one" });
    var nothing = [_]Wanted{};
    try expectOnly(&watcher, &nothing, &.{});
}

test "a root found below its own old name still ends the watch" {
    // The refilter walks the directory now at the root's name and finds the
    // watched one inside it, before the records of its moves are read.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "w");
    const watched = try below(root, "w");
    defer gpa.free(watched);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, watched, .{ .recursive = true });
    try wait.drain(&watcher, io);

    try tmp.dir.rename("w", tmp.dir, "x", io);
    try tmp.dir.createDir(io, "w", .default_dir);
    try tmp.dir.rename("x", tmp.dir, "w/x", io);
    try watcher.refilter(io, id, .{});
    var moved = [_]Wanted{.{ .id = id, .kind = .renamed, .path = watched }};
    try expectOnly(&watcher, &moved, &.{});
    try expect.equal(@as(usize, 0), watcher.stats().registrations);
}

test "a directory two watches reach is moved for both" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "d/x/sub");
    const inner_root = try below(root, "d");
    defer gpa.free(inner_root);
    const old = try below(root, "d/x");
    defer gpa.free(old);
    const new = try below(root, "d/y");
    defer gpa.free(new);
    const sub = try below(root, "d/y/sub");
    defer gpa.free(sub);
    const a = try below(root, "d/y/a");
    defer gpa.free(a);
    const b = try below(root, "d/y/sub/b");
    defer gpa.free(b);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const outer = try watcher.add(io, root, .{ .recursive = true });
    const inner = try watcher.add(io, inner_root, .{ .recursive = true });
    try wait.drain(&watcher, io);
    const held = watcher.stats().registrations;

    try tmp.dir.rename("d/x", tmp.dir, "d/y", io);
    var moved = [_]Wanted{
        .{ .id = outer, .kind = .renamed, .path = new, .from = old },
        .{ .id = inner, .kind = .renamed, .path = new, .from = old },
    };
    try expectOnly(&watcher, &moved, &.{sub});
    try expect.equal(held, watcher.stats().registrations);

    try tmp.dir.createDir(io, "d/y/a", .default_dir);
    try tmp.dir.createDir(io, "d/y/sub/b", .default_dir);
    var made = [_]Wanted{
        .{ .id = outer, .kind = .created, .path = a },
        .{ .id = inner, .kind = .created, .path = a },
        .{ .id = outer, .kind = .created, .path = b },
        .{ .id = inner, .kind = .created, .path = b },
    };
    try expectOnly(&watcher, &made, &.{});
}

test "a watch's own root moved inside a wider watch goes on in the wider one" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "d");
    const old = try below(root, "d");
    defer gpa.free(old);
    const new = try below(root, "e");
    defer gpa.free(new);
    const made = try below(root, "e/made");
    defer gpa.free(made);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const outer = try watcher.add(io, root, .{ .recursive = true });
    const inner = try watcher.add(io, old, .{ .recursive = true });
    try wait.drain(&watcher, io);

    try tmp.dir.rename("d", tmp.dir, "e", io);
    var moved = [_]Wanted{
        .{ .id = outer, .kind = .renamed, .path = new, .from = old },
        .{ .id = inner, .kind = .renamed, .path = old },
    };
    try expectOnly(&watcher, &moved, &.{});

    try tmp.dir.createDir(io, "e/made", .default_dir);
    var created = [_]Wanted{.{ .id = outer, .kind = .created, .path = made }};
    try expectOnly(&watcher, &created, &.{});
}

test "two watched names of one file are each reported by the watch on them" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "one", .data = "x" });
    try tmp.dir.hardLink("one", tmp.dir, "two", io, .{});
    const one = try below(root, "one");
    defer gpa.free(one);
    const two = try below(root, "two");
    defer gpa.free(two);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const first = try watcher.add(io, one, .{});
    const second = try watcher.add(io, two, .{});
    try wait.drain(&watcher, io);

    try tmp.dir.writeFile(io, .{ .sub_path = "one", .data = "xy" });
    var modified = [_]Wanted{
        .{ .id = first, .kind = .modified, .path = one },
        .{ .id = second, .kind = .modified, .path = two },
    };
    try expectOnly(&watcher, &modified, &.{});
}

test "a directory moved into one just made is watched under its new name" {
    // The new directory is read when its creation is, and what was moved
    // into it is there already, on a kernel watch it has under the old name
    // until the record of the move is read after.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "old/x/sub");
    const made = try below(root, "made");
    defer gpa.free(made);
    const old = try below(root, "old/x");
    defer gpa.free(old);
    const new = try below(root, "made/x");
    defer gpa.free(new);
    const sub = try below(root, "made/x/sub");
    defer gpa.free(sub);
    const inside = try below(root, "made/x/sub/inside");
    defer gpa.free(inside);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{ .recursive = true });
    try wait.drain(&watcher, io);

    try tmp.dir.createDir(io, "made", .default_dir);
    try tmp.dir.rename("old/x", tmp.dir, "made/x", io);
    var moved = [_]Wanted{
        .{ .id = id, .kind = .created, .path = made },
        .{ .id = id, .kind = .created, .path = new },
        .{ .id = id, .kind = .created, .path = sub },
        .{ .id = id, .kind = .removed, .path = old },
    };
    try expectOnly(&watcher, &moved, &.{});

    try tmp.dir.createDir(io, "made/x/sub/inside", .default_dir);
    var created = [_]Wanted{.{ .id = id, .kind = .created, .path = inside }};
    try expectOnly(&watcher, &created, &.{});
}

test "a directory made or moved where another one was is watched" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var outside = testing.tmpDir(.{});
    defer outside.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    for ([_][]const u8{ "left", "empty", "full" }) |name| try tmp.dir.createDirPath(io, name);
    const left = try below(root, "left");
    defer gpa.free(left);
    const empty = try below(root, "empty");
    defer gpa.free(empty);
    const full = try below(root, "full");
    defer gpa.free(full);
    const in_left = try below(root, "left/a");
    defer gpa.free(in_left);
    const in_empty = try below(root, "empty/a");
    defer gpa.free(in_empty);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{ .recursive = true });
    try wait.drain(&watcher, io);

    // One leaves the watch and its name is made again; one is renamed over
    // another, which goes.
    try tmp.dir.rename("left", outside.dir, "left", io);
    try tmp.dir.createDir(io, "left", .default_dir);
    try tmp.dir.rename("full", tmp.dir, "empty", io);
    var renamed = [_]Wanted{.{ .id = id, .kind = .renamed, .path = empty, .from = full }};
    try expectOnly(&watcher, &renamed, &.{left});
    try expect.equal(@as(usize, 3), watcher.stats().registrations);

    try tmp.dir.createDir(io, "left/a", .default_dir);
    try tmp.dir.createDir(io, "empty/a", .default_dir);
    var created = [_]Wanted{
        .{ .id = id, .kind = .created, .path = in_left },
        .{ .id = id, .kind = .created, .path = in_empty },
    };
    try expectOnly(&watcher, &created, &.{});
}

test "a walked directory the filter leaves out goes unreported when it is deleted or moved" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "deleted");
    try tmp.dir.createDirPath(io, "moved");

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    _ = try watcher.add(io, root, .{ .recursive = true, .filter = .{ .only = &.{"**/*.zig"} } });
    try wait.drain(&watcher, io);
    // Both are watched, for the names below them the filter keeps.
    try expect.equal(@as(usize, 3), watcher.stats().registrations);

    try tmp.dir.deleteDir(io, "deleted");
    try tmp.dir.rename("moved", tmp.dir, "again", io);
    var nothing = [_]Wanted{};
    try expectOnly(&watcher, &nothing, &.{});
    try expect.equal(@as(usize, 2), watcher.stats().registrations);
}

test "a directory gone before its creation is read is no hole in the watch" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const brief = try below(root, "brief");
    defer gpa.free(brief);
    const first = try below(root, "first");
    defer gpa.free(first);
    const final = try below(root, "final");
    defer gpa.free(final);
    const inside = try below(root, "final/inside");
    defer gpa.free(inside);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify, .history = 64 });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{ .recursive = true });
    try wait.drain(&watcher, io);
    const before = watcher.clock(io).?;

    // Deleted, and moved, before anything polls.
    try tmp.dir.createDir(io, "brief", .default_dir);
    try tmp.dir.deleteDir(io, "brief");
    try tmp.dir.createDir(io, "first", .default_dir);
    try tmp.dir.rename("first", tmp.dir, "final", io);
    var reported = [_]Wanted{
        .{ .id = id, .kind = .removed, .path = brief },
        .{ .id = id, .kind = .created, .path = first },
        .{ .id = id, .kind = .renamed, .path = final, .from = first },
    };
    try expectOnly(&watcher, &reported, &.{});

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try testing.expect(try watcher.since(io, arena_state.allocator(), id, before) != null);

    try tmp.dir.createDir(io, "final/inside", .default_dir);
    var created = [_]Wanted{.{ .id = id, .kind = .created, .path = inside }};
    try expectOnly(&watcher, &created, &.{});
}

test "a queue overflow registers the tree again as it is" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "old/sub");
    try tmp.dir.createDirPath(io, "replaced");
    try tmp.dir.createDirPath(io, "deleted");

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{ .recursive = true });
    try wait.drain(&watcher, io);

    // One made with one in it, one moved to where another was, one moved
    // away and one deleted: none of it is told.
    try tmp.dir.createDirPath(io, "made/deep");
    try tmp.dir.rename("replaced", tmp.dir, "aside", io);
    try tmp.dir.rename("old", tmp.dir, "replaced", io);
    try tmp.dir.deleteDir(io, "deleted");
    try loseQueue(&watcher, io);
    try expectBatch(&watcher, &.{.{ .id = id, .kind = .overflow, .path = root }});
    // The root, made, made/deep, aside, replaced and replaced/sub.
    try expect.equal(@as(usize, 6), watcher.stats().registrations);

    var created: [4]Wanted = undefined;
    var filled: usize = 0;
    defer for (created[0..filled]) |want| gpa.free(want.path);
    for (&created, [_][]const u8{ "made/a", "made/deep/a", "aside/a", "replaced/sub/a" }) |*want, name| {
        want.* = .{ .id = id, .kind = .created, .path = try below(root, name) };
        filled += 1;
        try tmp.dir.createDir(io, name, .default_dir);
    }
    try expectOnly(&watcher, &created, &.{});
}

test "a queue overflow that lost the root's own move ends the watch and says so" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "w/sub");
    const watched = try below(root, "w");
    defer gpa.free(watched);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, watched, .{ .recursive = true });
    try wait.drain(&watcher, io);

    // The name leads to a directory again, and not to the one watched.
    try tmp.dir.rename("w", tmp.dir, "x", io);
    try tmp.dir.createDir(io, "w", .default_dir);
    try loseQueue(&watcher, io);
    try expectBatch(&watcher, &.{.{ .id = id, .kind = .unwatched, .path = watched }});
    try expect.equal(@as(usize, 0), watcher.stats().registrations);
}

/// Fails every listing of a directory whose path ends in `name` with `err`,
/// as a system that will not have it listed goes on doing.
fn refusing(name: []const u8, err: anyerror) !*shakedown.FaultIo {
    return shakedown.FaultIo.init(std.testing.allocator, std.testing.io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .suffix = name } } },
        .fault = .{ .fail = err },
        .times = 0,
    }} });
}

test "a queue overflow that cannot list one watch's root ends that watch, and the others go on" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "refused/sub");
    try tmp.dir.createDirPath(io, "kept/sub");
    const refused = try below(root, "refused");
    defer gpa.free(refused);
    const kept = try below(root, "kept");
    defer gpa.free(kept);
    const inside = try below(root, "kept/sub/inside");
    defer gpa.free(inside);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const lost = try watcher.add(io, refused, .{ .recursive = true });
    const other = try watcher.add(io, kept, .{ .recursive = true });
    try wait.drain(&watcher, io);

    const fio = try refusing("refused", error.AccessDenied);
    defer fio.deinit();
    try loseQueue(&watcher, fio.io());
    try expectBatch(&watcher, &.{
        .{ .id = lost, .kind = .unwatched, .path = refused },
        .{ .id = other, .kind = .overflow, .path = kept },
    });
    try expect.equal(@as(usize, 2), watcher.stats().registrations);

    // Over, whatever the system says of it later; the other is watched.
    try tmp.dir.createDir(io, "refused/sub/inside", .default_dir);
    try tmp.dir.createDir(io, "kept/sub/inside", .default_dir);
    var created = [_]Wanted{.{ .id = other, .kind = .created, .path = inside }};
    try expectOnly(&watcher, &created, &.{});
}

test "a queue overflow that cannot list a directory below a root leaves a hole there and no other" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "refused/sub");
    try tmp.dir.createDirPath(io, "kept");
    const refused = try below(root, "refused");
    defer gpa.free(refused);
    const inside = try below(root, "kept/made/inside");
    defer gpa.free(inside);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{ .recursive = true });
    try wait.drain(&watcher, io);

    // One made that nobody is told of: the walk goes on to find it.
    try tmp.dir.createDirPath(io, "kept/made");
    const fio = try refusing("refused", error.AccessDenied);
    defer fio.deinit();
    try loseQueue(&watcher, fio.io());
    try expectBatch(&watcher, &.{.{ .id = id, .kind = .overflow, .path = root }});
    // The root, kept and kept/made.
    try expect.equal(@as(usize, 3), watcher.stats().registrations);

    try tmp.dir.createDir(io, "refused/sub/inside", .default_dir);
    try tmp.dir.createDir(io, "kept/made/inside", .default_dir);
    var wanted = [_]Wanted{
        .{ .id = id, .kind = .unwatched, .path = refused },
        .{ .id = id, .kind = .created, .path = inside },
    };
    try expectOnly(&watcher, &wanted, &.{});
}

test "a new directory that cannot be listed is a hole, and the records behind it are read" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const refused = try below(root, "refused");
    defer gpa.free(refused);
    const later = try below(root, "later");
    defer gpa.free(later);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{ .recursive = true });
    try wait.drain(&watcher, io);

    try tmp.dir.createDir(io, "refused", .default_dir);
    try tmp.dir.createDir(io, "later", .default_dir);
    const fio = try refusing("refused", error.AccessDenied);
    defer fio.deinit();
    // Both records are on the queue: read as one, and through the refusal.
    const n = &watcher.impl.inotify;
    var bytes: [read_buffer_len]u8 align(@alignOf(linux.inotify_event)) = undefined;
    const len = try posix.read(n.ifd, &bytes);
    try Inotify.test_access.handleRead(n, fio.io(), bytes[0..len], &watcher.batch);
    try expectBatch(&watcher, &.{
        .{ .id = id, .kind = .created, .path = refused },
        .{ .id = id, .kind = .created, .path = later },
    });
    // The root and later.
    try expect.equal(@as(usize, 2), watcher.stats().registrations);
    var holes = [_]Wanted{.{ .id = id, .kind = .unwatched, .path = refused }};
    try expectOnly(&watcher, &holes, &.{});
}

test "a directory past the user's watch limit is a hole whose reason is the limit" {
    // The limit is the machine's, and lowering it takes an administrator:
    // the refusal is the one `inotify_add_watch` comes back with.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "limited");
    try tmp.dir.createDirPath(io, "denied");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{ .recursive = true });
    try wait.drain(&watcher, io);
    for ([_][]const u8{ "limited", "denied" }, [_]anyerror{ error.WatchLimitReached, error.AccessDenied }) |name, err| {
        const subject = try below(root, name);
        defer gpa.free(subject);
        try Inotify.test_access.forgo(&watcher.impl.inotify, io, id, subject, err, &watcher.batch);
    }
    const events = try watcher.poll(io, ms(0));
    try expect.equal(@as(usize, 2), events.len);
    for (events) |event| {
        const limited = std.mem.endsWith(u8, event.path, "limited");
        try expect.equal(lookout.Kind.unwatched, event.kind);
        try expect.equal(@as(?lookout.Refusal, if (limited) .watch_limit else .access_denied), event.refusal);
    }
    // The root is still watched.
    try expect.equal(@as(usize, 1), watcher.stats().registrations);
}

test "a directory refused for the moment keeps its watch, said once, and is walked again" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    // At the watch's root, and below it.
    for ([_][]const u8{ ".", "refused" }) |at| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "refused/sub");
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const refused = if (std.mem.eql(u8, at, ".")) root else "refused";
        const inside = try below(root, "refused/sub/made/inside");
        defer gpa.free(inside);

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
        defer watcher.deinit(io);
        const id = try watcher.add(io, root, .{ .recursive = true });
        try wait.drain(&watcher, io);

        // One made that nobody is told of.
        try tmp.dir.createDirPath(io, "refused/sub/made");
        const fio = try refusing(refused, error.ProcessFdQuotaExceeded);
        defer fio.deinit();
        try loseQueue(&watcher, fio.io());
        try expectBatch(&watcher, &.{.{ .id = id, .kind = .overflow, .path = root }});
        try testing.expect(watcher.impl.inotify.owes());
        try expect.equal(@as(usize, 1), (try watcher.poll(fio.io(), ms(0))).len);

        // Asked again and refused again, there is no more to say.
        wait.hurry(&watcher);
        try expect.equal(@as(usize, 0), (try watcher.poll(fio.io(), ms(0))).len);
        try testing.expect(watcher.impl.inotify.owes());

        // Whole again: what was missed until now is told as missed.
        wait.hurry(&watcher);
        const events = try watcher.poll(io, ms(0));
        try expect.equal(@as(usize, 1), events.len);
        try expect.equal(lookout.Kind.overflow, events[0].kind);
        try testing.expect(!watcher.impl.inotify.owes());
        try expect.equal(@as(usize, 4), watcher.stats().registrations);
        try tmp.dir.createDir(io, "refused/sub/made/inside", .default_dir);
        var created = [_]Wanted{.{ .id = id, .kind = .created, .path = inside }};
        try expectOnly(&watcher, &created, &.{});
    }
}

test "a watch whose file system is unmounted says so" {
    // inotify(7): "IN_UNMOUNT: Filesystem containing watched object was
    // unmounted. In addition, an IN_IGNORED event will subsequently be
    // generated for the watch descriptor." Unmounting is root's to do, so
    // the records are written here the way the kernel writes them.
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "mounted/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "x" });
    const mounted = try below(root, "mounted");
    defer gpa.free(mounted);
    const file = try below(root, "file");
    defer gpa.free(file);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    // Added first, so each registration below is known by its place: the
    // file's, the root's, then the directories' from the top.
    const single = try watcher.add(io, file, .{});
    const tree = try watcher.add(io, root, .{ .recursive = true });
    try wait.drain(&watcher, io);
    const n = &watcher.impl.inotify;
    try expect.equal(@as(usize, 4), n.registrationCount());
    const file_wd = n.wds.keys()[0];
    const root_wd = n.wds.keys()[1];
    const mounted_wd = n.wds.keys()[2];

    // Below a root it is a hole, and what was in it is gone with it.
    try feed(&watcher, io, mounted_wd, linux.IN.UNMOUNT);
    try feed(&watcher, io, mounted_wd, linux.IN.IGNORED);
    try expectBatch(&watcher, &.{.{ .id = tree, .kind = .unwatched, .path = mounted }});
    try expect.equal(@as(usize, 2), n.registrationCount());

    // At one it is the end of the watch.
    _ = try watcher.poll(io, ms(0));
    for ([_]i32{ root_wd, file_wd }) |wd| {
        try feed(&watcher, io, wd, linux.IN.UNMOUNT);
        try feed(&watcher, io, wd, linux.IN.IGNORED);
    }
    try expectBatch(&watcher, &.{
        .{ .id = tree, .kind = .removed, .path = root },
        .{ .id = single, .kind = .removed, .path = file },
    });
    try expect.equal(@as(usize, 0), n.registrationCount());
}
