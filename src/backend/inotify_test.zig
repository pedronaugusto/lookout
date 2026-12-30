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
const path_cmp = @import("../path.zig");
const identity = @import("../identity.zig");
const gen = shakedown.gen;
const Target = lookout.Target;
const Inotify = @import("Inotify.zig");
const walk = @import("../walk.zig");
const timing = @import("../timing.zig");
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
    try dropQueue(watcher);
    try feed(watcher, io, -1, linux.IN.Q_OVERFLOW);
}

/// Takes every record off the watcher's queue unread.
fn dropQueue(watcher: *lookout.Watcher) !void {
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

test "a watched path removed or replaced while it is held open is removed at once" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    for ([_]enum { file, replaced, directory }{ .file, .replaced, .directory }) |what| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const watched = try below(root, "held");
        defer gpa.free(watched);
        if (what == .directory)
            try tmp.dir.createDir(io, "held", .default_dir)
        else
            try tmp.dir.writeFile(io, .{ .sub_path = "held", .data = "x" });
        const held = try tmp.dir.openFile(io, "held", .{});
        defer held.close(io);

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
        defer watcher.deinit(io);
        const id = try watcher.add(io, watched, .{});
        // Another watch in the same directory, which goes on.
        try tmp.dir.createDir(io, "beside", .default_dir);
        const beside = try below(root, "beside");
        defer gpa.free(beside);
        const other = try watcher.add(io, beside, .{});
        try wait.drain(&watcher, io);
        switch (what) {
            .file => try tmp.dir.deleteFile(io, "held"),
            .replaced => {
                try tmp.dir.writeFile(io, .{ .sub_path = "new", .data = "y" });
                try tmp.dir.rename("new", tmp.dir, "held", io);
            },
            .directory => {
                try tmp.dir.deleteDir(io, "held");
                try tmp.dir.createDir(io, "held", .default_dir);
            },
        }
        var removed = [_]Wanted{.{ .id = id, .kind = .removed, .path = watched }};
        try expectOnly(&watcher, &removed, &.{});
        try expect.equal(@as(usize, 1), watcher.stats().registrations);
        try expectIndexed(&watcher);

        try tmp.dir.deleteDir(io, "beside");
        var both = [_]Wanted{.{ .id = other, .kind = .removed, .path = beside }};
        try expectOnly(&watcher, &both, &.{});
        try expect.equal(@as(usize, 0), watcher.stats().registrations);
        try expect.equal(@as(usize, 0), watcher.impl.inotify.above.count());
    }
}

test "a watched file that is changed and then moved is renamed, though both are read after the move" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const watched = try below(root, "f");
    defer gpa.free(watched);
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, watched, .{});
    try wait.drain(&watcher, io);

    try tmp.dir.setFilePermissions(io, "f", .fromMode(0o600), .{});
    try tmp.dir.rename("f", tmp.dir, "g", io);
    var moved = [_]Wanted{.{ .id = id, .kind = .renamed, .path = watched }};
    try expectOnly(&watcher, &moved, &.{});
    try expect.equal(@as(usize, 0), watcher.stats().registrations);
}

test "a watched file not at its name ends its watch with what the next records say, or as removed" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    for ([_]enum { moved, back, removed }{ .moved, .back, .removed }) |what| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const watched = try below(root, "f");
        defer gpa.free(watched);
        try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
        // Open, so that the kernel says no more than that a name went.
        const held = try tmp.dir.openFile(io, "f", .{});
        defer held.close(io);
        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
        defer watcher.deinit(io);
        const id = try watcher.add(io, watched, .{});
        try wait.drain(&watcher, io);
        const n = &watcher.impl.inotify;
        const wd = n.wds.keys()[0];

        if (what == .removed) try tmp.dir.deleteFile(io, "f") else try tmp.dir.rename("f", tmp.dir, "g", io);
        try dropQueue(&watcher);
        // The record of a change, read alone after the name went.
        try feed(&watcher, io, wd, linux.IN.ATTRIB);
        try expectBatch(&watcher, &.{});
        try expect.equal(@as(usize, 1), watcher.stats().registrations);

        if (what == .moved) {
            try feed(&watcher, io, wd, linux.IN.MOVE_SELF);
            try expectBatch(&watcher, &.{.{ .id = id, .kind = .renamed, .path = watched }});
        } else {
            if (what == .back) try tmp.dir.rename("g", tmp.dir, "f", io);
            try dropQueue(&watcher);
            // Nothing more is on the queue, and one look decides.
            const events = try watcher.poll(io, ms(0));
            try expect.equal(@as(usize, 1), events.len);
            try expect.equal(id, events[0].id);
            try expect.equal(if (what == .back) lookout.Kind.attributes else .removed, events[0].kind);
            try testing.expectEqualStrings(watched, events[0].path);
            var nothing = [_]Wanted{};
            try expectOnly(&watcher, &nothing, &.{});
        }
        try expect.equal(@as(usize, if (what == .back) 1 else 0), watcher.stats().registrations);
        try expect.equal(@as(usize, 0), n.nameless.count());
        try expectIndexed(&watcher);
    }
}

test "a wait for the other half of a rename ends while there is always more to read" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDir(io, "in", .default_dir);
    const in = try below(root, "in");
    defer gpa.free(in);
    const gone = try below(in, "f");
    defer gpa.free(gone);
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, in, .{});
    const n = &watcher.impl.inotify;
    // Zeros without end, each header's worth a record of no watch.
    const endless = try std.Io.Dir.openFileAbsolute(io, "/dev/zero", .{});
    defer endless.close(io);

    // Each returns, or the test does not end.
    for ([_]enum { timeout, wake }{ .timeout, .wake }) |ends| {
        try tmp.dir.writeFile(io, .{ .sub_path = "in/f", .data = "x" });
        try wait.drain(&watcher, io);
        try tmp.dir.rename("in/f", tmp.dir, "f", io);
        try readQueue(&watcher, io);
        try expect.equal(@as(usize, 1), n.pending_renames.count());

        const queue = n.ifd;
        n.ifd = endless.handle;
        defer n.ifd = queue;
        if (ends == .wake) watcher.wakeup.signal();
        const events = try watcher.poll(io, if (ends == .wake) .none else ms(0));
        try expect.equal(@as(usize, 1), events.len);
        try expect.equal(id, events[0].id);
        try expect.equal(lookout.Kind.removed, events[0].kind);
        try testing.expectEqualStrings(gone, events[0].path);
        // The wake was this wait's, and the next is not ended by it.
        var next: timing.Patience = .{};
        try testing.expect(!try next.over(io, &watcher.wakeup, .none, .unblocked));
    }
}

test "a watch let go of leaves the one on the directory now at its name whole" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "in/p/d");
    try tmp.dir.createDirPath(io, "out");
    const in = try tmp.dir.realPathFileAlloc(io, "in", gpa);
    defer gpa.free(in);
    const parent = try below(in, "p");
    defer gpa.free(parent);
    const inner = try below(in, "p/d");
    defer gpa.free(inner);
    const made = try below(in, "p/made");
    defer gpa.free(made);
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    // The first watch ends at the move, and the second keeps what it was on
    // for the sake of its own directory.
    _ = try watcher.add(io, parent, .{});
    _ = try watcher.add(io, inner, .{});
    try wait.drain(&watcher, io);
    try tmp.dir.rename("in/p", tmp.dir, "out/q", io);
    try tmp.dir.createDir(io, "in/p", .default_dir);
    // Taken before the move is read, it has the new directory under the name.
    const whole = try watcher.add(io, in, .{ .recursive = true });
    try wait.drain(&watcher, io);
    try expectIndexed(&watcher);

    try tmp.dir.writeFile(io, .{ .sub_path = "in/p/made", .data = "x" });
    var wanted = [_]Wanted{.{ .id = whole, .kind = .created, .path = made }};
    try expectOnly(&watcher, &wanted, &.{made});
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

test "two directories that exchange names are both watched after it" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    // Both below the watch, and one of them outside it, which the exchange
    // names first or second.
    for ([_][2][:0]const u8{ .{ "w/a", "w/b" }, .{ "w/a", "x" }, .{ "x", "w/a" } }) |names| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "w/a/in");
        try tmp.dir.createDirPath(io, "w/b");
        try tmp.dir.createDirPath(io, "x");
        const watched = try tmp.dir.realPathFileAlloc(io, "w", gpa);
        defer gpa.free(watched);

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
        defer watcher.deinit(io);
        const id = try watcher.add(io, watched, .{ .recursive = true });
        try wait.drain(&watcher, io);
        const rc = linux.renameat2(tmp.dir.handle, names[0], tmp.dir.handle, names[1], .{ .EXCHANGE = true });
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            // A file system without it.
            .INVAL, .NOSYS => return error.SkipZigTest,
            else => return error.Unexpected,
        }
        try wait.drain(&watcher, io);
        const inside = std.mem.eql(u8, names[1], "w/b");
        try expect.equal(@as(usize, if (inside) 4 else 3), watcher.stats().registrations);

        try tmp.dir.writeFile(io, .{ .sub_path = "w/a/one", .data = "x" });
        try tmp.dir.writeFile(io, .{ .sub_path = "w/b/two", .data = "x" });
        const one = try below(watched, "a/one");
        defer gpa.free(one);
        const two = try below(watched, "b/two");
        defer gpa.free(two);
        var created = [_]Wanted{ .{ .id = id, .kind = .created, .path = one }, .{ .id = id, .kind = .created, .path = two } };
        try expectOnly(&watcher, &created, &.{ one, two });
    }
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

test "a subdirectory whose listing does not say what it is is watched" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var untyped: walk.test_access.Untyped.L = .init(testing.io, .{});
    const io = untyped.io();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "sub");
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{ .recursive = true });

    try tmp.dir.createDirPath(testing.io, "sub/made");
    var wanted = [_]Wanted{.{ .id = id, .path = try below(root, "sub/made"), .kind = .created }};
    defer gpa.free(wanted[0].path);
    try expectOnly(&watcher, &wanted, &.{});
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

/// Has the backend read every record on its queue, straight into the batch
/// the next poll returns.
fn readQueue(watcher: *lookout.Watcher, io: std.Io) !void {
    const n = &watcher.impl.inotify;
    // inotify queues an event as the call that caused it returns, so
    // whatever the test did is all there to be read.
    var bytes: [read_buffer_len]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        const len = posix.read(n.ifd, &bytes) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return err,
        };
        if (len == 0) return;
        try Inotify.test_access.handleRead(n, io, bytes[0..len], &watcher.batch);
    }
}

test "a directory that is new to a watch is listed once" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    const inside = 16;
    // Made under the watch, and let in by a new filter.
    for ([_]enum { made, admitted }{ .made, .admitted }) |how| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var outside = testing.tmpDir(.{});
        defer outside.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const new = try below(root, "new");
        defer gpa.free(new);
        const first = try below(root, "new/0");
        defer gpa.free(first);

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
        defer watcher.deinit(io);
        // The names compare as the caller says, so nothing is opened to ask.
        const id = try watcher.add(io, root, .{
            .recursive = true,
            .filter = if (how == .admitted) .{ .ignore = &.{"new"} } else .{},
            .identity = .{},
        });
        try wait.drain(&watcher, io);
        var name: [32]u8 = undefined;
        for (0..inside) |i| try outside.dir.createDirPath(io, try std.mem.print(&name, "new/{d}/deep", .{i}));
        try outside.dir.rename("new", tmp.dir, "new", io);

        const fio = try shakedown.FaultIo.init(gpa, io, .{});
        defer fio.deinit();
        const n = &watcher.impl.inotify;
        const listed = 1 + 2 * inside;
        switch (how) {
            .made => {
                try readQueue(&watcher, fio.io());
                try expect.equal(@as(usize, listed), fio.count(.dirOpenDir));
            },
            .admitted => {
                try readQueue(&watcher, io);
                try expect.equal(@as(?usize, null), n.budget.count(new));
                try watcher.refilter(fio.io(), id, .{});
                // The root too, which the walk goes through.
                try expect.equal(@as(usize, 1 + listed), fio.count(.dirOpenDir));
            },
        }
        try expect.equal(@as(?usize, inside), n.budget.count(new));
        try expect.equal(@as(?usize, 1), n.budget.count(first));
        try expect.equal(@as(usize, 0), n.budget.walking.count());
    }
}

test "a record that changes no registration allocates nothing" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.createDirPath(io, "in");
    try tmp.dir.writeFile(io, .{ .sub_path = "in/file", .data = "x" });
    const in = try below(root, "in");
    defer testing.allocator.free(in);

    var counting: shakedown.alloc.Counting = .init(testing.allocator);
    var watcher: lookout.Watcher = try .init(counting.allocator(), io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    // Two watches reach the directory.
    _ = try watcher.add(io, root, .{ .recursive = true });
    _ = try watcher.add(io, in, .{});
    try wait.drain(&watcher, io);

    // The first change has the paths recorded and the directory counted.
    const file = try tmp.dir.openFile(io, "in/file", .{ .mode = .read_write });
    defer file.close(io);
    try file.writePositionalAll(io, "1", 0);
    try readQueue(&watcher, io);
    try expect.equal(@as(usize, 2), watcher.batch.events.items.len);
    const before = counting;
    for (0..50) |_| {
        // Read one by one, as the kernel makes one of two alike in a row.
        try file.writePositionalAll(io, "2", 0);
        try readQueue(&watcher, io);
    }
    try expect.equal(before.allocations, counting.allocations);
    try expect.equal(before.resizes, counting.resizes);
    try expect.equal(before.remaps, counting.remaps);
    try expect.equal(before.frees, counting.frees);
    try expect.equal(@as(usize, 2), watcher.batch.events.items.len);
}

test "a filter asks once how a directory compares names for all the changes of a read" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // In a directory of the test's own: a directory another test removes
    // beside a watched one is in the queue too, and is asked past.
    var dir = try tmp.dir.createDirPathOpen(io, "watched", .{});
    defer dir.close(io);
    const root = try dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    // Asked of the system, or answered by the caller.
    for ([_]?lookout.NamePolicy{ null, .{} }, [_]usize{ 1, 0 }) |given, expected| {
        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
        defer watcher.deinit(io);
        _ = try watcher.add(io, root, .{ .recursive = true, .filter = .{ .ignore = &.{"*.tmp"} }, .identity = given });
        try wait.drain(&watcher, io);
        for (0..40) |i| {
            var name: [16]u8 = undefined;
            try dir.writeFile(io, .{ .sub_path = try std.mem.print(&name, "{d}.{s}", .{ i, if (i % 2 == 0) "txt" else "tmp" }), .data = "x" });
        }
        const before = identity.test_access.reads;
        try readQueue(&watcher, io);
        try expect.equal(expected, identity.test_access.reads - before);
        try expect.equal(@as(usize, 20), watcher.batch.events.items.len);
    }
}

/// Fails when `twice`, the paths looked at for twice as many of something,
/// is past twice `once` by more than an eighth: what every one of them adds
/// to the cost of every other makes it nearer four times.
fn expectLinear(what: []const u8, once: usize, twice: usize) !void {
    if (twice * 4 > once * 9) std.debug.print("{s}: {d} paths looked at, and {d} for twice as many\n", .{ what, once, twice });
    try std.testing.expect(once != 0);
    try std.testing.expect(twice * 4 <= once * 9);
}

/// Makes, removes or renames the directories `in/<prefix>0` and on.
fn eachBelow(dir: std.Io.Dir, comptime prefix: []const u8, count: usize, change: enum { make, remove, rename }) !void {
    const io = std.testing.io;
    for (0..count) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.mem.print(&name_buf, "in/" ++ prefix ++ "{d}", .{i});
        switch (change) {
            .make => try dir.createDirPath(io, name),
            .remove => try dir.deleteDir(io, name),
            .rename => {
                var new_buf: [40]u8 = undefined;
                try dir.rename(name, dir, try std.mem.print(&new_buf, "in/renamed-" ++ prefix ++ "{d}", .{i}), io);
            },
        }
    }
}

test "registering twice as many directories looks at twice as many paths" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    const Cost = struct { added: usize, admitted: usize, arrived: usize };
    var costs: [2]Cost = undefined;
    for (&costs, [_]usize{ 100, 200 }) |*cost, count| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var outside = testing.tmpDir(.{});
        defer outside.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        try eachBelow(tmp.dir, "d", count, .make);
        try eachBelow(outside.dir, "d", count, .make);

        // By a new watch.
        var before: usize = undefined;
        {
            var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
            defer watcher.deinit(io);
            before = path_cmp.test_access.looks;
            _ = try watcher.add(io, root, .{ .recursive = true });
            cost.added = path_cmp.test_access.looks - before;
            try expect.equal(count + 2, watcher.stats().registrations);
        }

        // By a filter that lets them in.
        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
        defer watcher.deinit(io);
        const id = try watcher.add(io, root, .{ .recursive = true, .filter = .{ .ignore = &.{"in"} } });
        try expect.equal(@as(usize, 1), watcher.stats().registrations);
        before = path_cmp.test_access.looks;
        try watcher.refilter(io, id, .{});
        cost.admitted = path_cmp.test_access.looks - before;
        try expect.equal(count + 2, watcher.stats().registrations);

        // By a tree moved into the watched one.
        try outside.dir.rename("in", tmp.dir, "arrived", io);
        before = path_cmp.test_access.looks;
        try readQueue(&watcher, io);
        cost.arrived = path_cmp.test_access.looks - before;
        try expect.equal(2 * count + 3, watcher.stats().registrations);
    }
    try expectLinear("added", costs[0].added, costs[1].added);
    try expectLinear("admitted", costs[0].admitted, costs[1].admitted);
    try expectLinear("arrived", costs[0].arrived, costs[1].arrived);
}

test "letting go of twice as many directories looks at twice as many paths" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    const Cost = struct { moved: usize, deleted: usize, lost: usize, removed: usize };
    var costs: [2]Cost = undefined;
    for (&costs, [_]usize{ 100, 200 }) |*cost, count| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const in = try below(root, "in");
        defer gpa.free(in);
        try tmp.dir.createDir(io, "in", .default_dir);

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
        defer watcher.deinit(io);
        const id = try watcher.add(io, root, .{ .recursive = true });
        // Made while they are watched, so that the entries of each are
        // counted too.
        try eachBelow(tmp.dir, "d", count, .make);
        try readQueue(&watcher, io);
        try expect.equal(count + 2, watcher.stats().registrations);

        // Each moved, and watched where it is now.
        try eachBelow(tmp.dir, "d", count, .rename);
        var before = path_cmp.test_access.looks;
        try readQueue(&watcher, io);
        cost.moved = path_cmp.test_access.looks - before;
        try expect.equal(count + 2, watcher.stats().registrations);

        // Each deleted.
        try eachBelow(tmp.dir, "renamed-d", count, .remove);
        before = path_cmp.test_access.looks;
        try readQueue(&watcher, io);
        cost.deleted = path_cmp.test_access.looks - before;
        try expect.equal(@as(usize, 2), watcher.stats().registrations);

        // Each deleted, and the records of it lost.
        try eachBelow(tmp.dir, "l", count, .make);
        try readQueue(&watcher, io);
        try eachBelow(tmp.dir, "l", count, .remove);
        before = path_cmp.test_access.looks;
        try loseQueue(&watcher, io);
        cost.lost = path_cmp.test_access.looks - before;
        try expect.equal(@as(usize, 2), watcher.stats().registrations);

        // The watch removed, and another left on all of them but the root.
        try eachBelow(tmp.dir, "k", count, .make);
        try readQueue(&watcher, io);
        _ = try watcher.add(io, in, .{ .recursive = true });
        before = path_cmp.test_access.looks;
        watcher.remove(io, id);
        cost.removed = path_cmp.test_access.looks - before;
        try expect.equal(count + 1, watcher.stats().registrations);
    }
    try expectLinear("moved", costs[0].moved, costs[1].moved);
    try expectLinear("deleted", costs[0].deleted, costs[1].deleted);
    try expectLinear("lost", costs[0].lost, costs[1].lost);
    try expectLinear("removed", costs[0].removed, costs[1].removed);
}

test "a queue overflow costs each watch its own registrations" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var costs: [2]usize = undefined;
    for (&costs, [_]usize{ 100, 200 }) |*cost, count| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        try eachBelow(tmp.dir, "d", count, .make);

        var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
        defer watcher.deinit(io);
        for (0..count) |i| {
            var name_buf: [32]u8 = undefined;
            const watched = try below(root, try std.mem.print(&name_buf, "in/d{d}", .{i}));
            defer gpa.free(watched);
            _ = try watcher.add(io, watched, .{ .recursive = true });
        }
        const before = path_cmp.test_access.looks;
        try loseQueue(&watcher, io);
        cost.* = path_cmp.test_access.looks - before;
        try expect.equal(count, watcher.stats().registrations);
    }
    try expectLinear("overflowed", costs[0], costs[1]);
}

/// Fails unless what the backend has by path is what putting each of its
/// registrations in anew would make it: one holder for every owner, at the
/// owner's path, and nothing else.
fn expectIndexed(watcher: *const lookout.Watcher) !void {
    const testing = std.testing;
    const n = &watcher.impl.inotify;
    var owners: usize = 0;
    for (n.wds.keys(), n.wds.values()) |wd, registration| {
        try testing.expect(registration.owners.items.len != 0);
        for (registration.owners.items) |owner| {
            owners += 1;
            const watch = n.watches.getPtr(owner.watch) orelse return error.OwnerIsNoWatch;
            try testing.expect(path_cmp.within(watch.root, owner.path));
            const place = n.places.get(owner.path) orelse return error.OwnerHasNoPlace;
            // The place's own copy of the path, and the only one.
            try testing.expect(place.path.ptr == owner.path.ptr);
            var held: usize = 0;
            for (place.value.?.items) |holder| {
                if (holder.watch == owner.watch and holder.wd == wd) held += 1;
            }
            try expect.equal(@as(usize, 1), held);
        }
    }
    var holders: usize = 0;
    var places = n.places.all();
    while (places.next()) |place| {
        try testing.expect(place.value.?.items.len != 0);
        holders += place.value.?.items.len;
    }
    try expect.equal(owners, holders);
    try testing.expect(n.places.sound());
    var listed: usize = 0;
    for (n.above.keys(), n.above.values()) |wd, ids| {
        try testing.expect(ids.items.len != 0);
        listed += ids.items.len;
        for (ids.items) |id| try expect.equal(@as(?i32, wd), (n.watches.get(id) orelse return error.ListedIsNoWatch).above);
    }
    for (n.watches.values()) |watch| listed -= @intFromBool(watch.above != null);
    try expect.equal(@as(usize, 0), listed);
}

test "two registrations at one path, and two paths of one registration, are each let go of alone" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDir(io, "again", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "one", .data = "x" });
    try tmp.dir.hardLink("one", tmp.dir, "two", io, .{});
    const again = try below(root, "again");
    defer gpa.free(again);
    const one = try below(root, "one");
    defer gpa.free(one);
    const two = try below(root, "two");
    defer gpa.free(two);

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const n = &watcher.impl.inotify;
    const id = try watcher.add(io, root, .{ .recursive = true });

    // The directory made again is found by a walk before the record of the
    // first one's going is read.
    try tmp.dir.deleteDir(io, "again");
    try tmp.dir.createDir(io, "again", .default_dir);
    try watcher.refilter(io, id, .{});
    try expect.equal(@as(usize, 3), n.registrationCount());
    try expect.equal(@as(usize, 2), n.places.getPtr(again).?.items.len);
    try expectIndexed(&watcher);
    try readQueue(&watcher, io);
    try expect.equal(@as(usize, 2), n.registrationCount());
    try expect.equal(@as(usize, 1), n.places.getPtr(again).?.items.len);
    try expectIndexed(&watcher);

    const first = try watcher.add(io, one, .{});
    const second = try watcher.add(io, two, .{});
    try expect.equal(@as(usize, 3), n.registrationCount());
    try expectIndexed(&watcher);
    watcher.remove(io, first);
    try expect.equal(@as(usize, 3), n.registrationCount());
    try testing.expect(n.places.get(one) == null);
    try expectIndexed(&watcher);
    watcher.remove(io, second);
    try expect.equal(@as(usize, 2), n.registrationCount());
    try expectIndexed(&watcher);
}

test "any run of changes leaves the same registrations by path as by descriptor" {
    try shakedown.check(std.testing.allocator, {}, anyChanges, .{ .cases = 64 });
}

fn anyChanges(_: void, c: *shakedown.Case) !void {
    const s = c.source;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // So few that each is made again, moved onto another and watched twice.
    const names = [_][]const u8{ "a", "a/a", "a/a/b", "a/b", "b", "b/a", "b/a/b", "b/b" };

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "a/a/b");
    try tmp.dir.createDirPath(io, "b");

    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    const outer = try watcher.add(io, root, .{ .recursive = true });
    var inner: [3]?lookout.WatchId = @splat(null);

    var steps: usize = 0;
    while (steps < 40 and s.more(16)) : (steps += 1) {
        const name = gen.oneOf(s, []const u8, &names);
        switch (gen.intRange(s, u8, 0, 8)) {
            0, 1 => try tmp.dir.createDirPath(io, name),
            2 => try tmp.dir.deleteTree(io, name),
            3, 4 => {
                const to = gen.oneOf(s, []const u8, &names);
                // Not into itself.
                if (!path_cmp.within(name, to)) tmp.dir.rename(name, tmp.dir, to, io) catch |err| switch (err) {
                    error.FileNotFound, error.DirNotEmpty => {},
                    else => return err,
                };
            },
            5 => {
                const slot = &inner[gen.intRange(s, usize, 0, inner.len - 1)];
                if (slot.*) |id| {
                    watcher.remove(io, id);
                    slot.* = null;
                } else {
                    const watched = try below(root, name);
                    defer gpa.free(watched);
                    slot.* = watcher.add(io, watched, .{ .recursive = gen.boolean(s) }) catch |err| switch (err) {
                        error.FileNotFound, error.PathAlreadyWatched => null,
                        else => return err,
                    };
                }
            },
            6 => {
                const ignored: []const []const u8 = if (gen.boolean(s)) &.{"b"} else &.{};
                try watcher.refilter(io, outer, .{ .ignore = ignored });
            },
            7 => try loseQueue(&watcher, io),
            else => try readQueue(&watcher, io),
        }
        try expectIndexed(&watcher);
    }
}

test "a failed allocation leaves the same registrations by path as by descriptor" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.createDirPath(io, "in/a/b");
    try tmp.dir.createDir(io, "out", .default_dir);
    const in = try below(root, "in");
    defer gpa.free(in);

    var failing = testing.FailingAllocator.init(gpa, .{});
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify });
    defer watcher.deinit(io);
    // The backend's own allocations, each of which fails in its turn, and
    // every one after it.
    const n = &watcher.impl.inotify;
    n.gpa = failing.allocator();
    n.budget.gpa = failing.allocator();
    const never = std.math.maxInt(usize);

    // A watch, one inside it on what it leaves out, and then the first let
    // in there too, so that each descriptor has two owners.
    var outer: ?lookout.WatchId = null;
    var after: usize = 0;
    while (outer == null) : (after += 1) {
        failing.fail_index = failing.alloc_index + after;
        const answer = watcher.add(io, root, .{ .recursive = true, .filter = .{ .ignore = &.{"in"} } });
        failing.fail_index = never;
        if (answer) |id| outer = id else |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(@as(usize, 0), n.registrationCount());
        }
        try expectIndexed(&watcher);
    }
    try expect.equal(@as(usize, 2), n.registrationCount());

    var inner: ?lookout.WatchId = null;
    after = 0;
    while (inner == null) : (after += 1) {
        failing.fail_index = failing.alloc_index + after;
        const answer = watcher.add(io, in, .{ .recursive = true });
        failing.fail_index = never;
        if (answer) |id| inner = id else |err| {
            try expect.equal(error.OutOfMemory, err);
            try expect.equal(@as(usize, 2), n.registrationCount());
        }
        try expectIndexed(&watcher);
    }
    try expect.equal(@as(usize, 5), n.registrationCount());

    after = 0;
    while (true) : (after += 1) {
        failing.fail_index = failing.alloc_index + after;
        const answer = watcher.refilter(io, outer.?, .{});
        failing.fail_index = never;
        try expectIndexed(&watcher);
        try expect.equal(@as(usize, 5), n.registrationCount());
        if (answer) |_| break else |err| try expect.equal(error.OutOfMemory, err);
    }

    // A directory moved out of the inner watch, and back, with one made and
    // deleted beside it: the records read, and then lost.
    var turn: usize = 0;
    for ([_]bool{ false, true }) |lost| {
        after = 0;
        while (true) : (after += 1) {
            turn += 1;
            if (turn % 2 == 1) {
                try tmp.dir.rename("in/a", tmp.dir, "out/a", io);
                try tmp.dir.createDirPath(io, "in/made");
            } else {
                try tmp.dir.rename("out/a", tmp.dir, "in/a", io);
                try tmp.dir.deleteDir(io, "in/made");
            }
            failing.has_induced_failure = false;
            failing.fail_index = failing.alloc_index + after;
            const answer = if (lost) loseQueue(&watcher, io) else readQueue(&watcher, io);
            failing.fail_index = never;
            if (answer) |_| {} else |err| try expect.equal(error.OutOfMemory, err);
            try expectIndexed(&watcher);
            const failed = failing.has_induced_failure;
            // What a failed read had left of its records is lost with it.
            if (failed) try loseQueue(&watcher, io);
            try expectIndexed(&watcher);
            // The root, in, out, a and a/b, and the one made.
            try expect.equal(5 + turn % 2, n.registrationCount());
            if (!failed) break;
        }
        try testing.expect(after != 0);
    }
}

test "a file that loses its name while it is open ends every watch on it, metadata not chosen" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    // Two names of one file, which the kernel has one descriptor for.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    try tmp.dir.hardLink("a.txt", tmp.dir, "b.txt", io, .{});
    const a = try below(root, "a.txt");
    defer gpa.free(a);
    const b = try below(root, "b.txt");
    defer gpa.free(b);
    const files = [_][]const u8{ a, b };
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify, .kinds = .{ .attributes = false } });
    defer watcher.deinit(io);
    var ids: [files.len]lookout.WatchId = undefined;
    for (files, &ids) |file, *id| id.* = try watcher.add(io, file, .{});
    // Told of the same removals by the directory, which is not what is asked.
    _ = try watcher.add(io, root, .{ .recursive = true });
    try wait.drain(&watcher, io);

    // The kernel says that the file has one name less, and no more than that
    // for as long as it is open (inotify(7), IN_ATTRIB).
    const held = try tmp.dir.openFile(io, "a.txt", .{});
    defer held.close(io);
    try tmp.dir.setFilePermissions(io, "a.txt", .fromMode(0o600), .{});
    for ([_][]const u8{ "a.txt", "b.txt" }) |name| try tmp.dir.deleteFile(io, name);
    var ended: [files.len]bool = @splat(false);
    var pace: wait.Pace = try .start(&watcher);
    defer pace.end();
    while (try pace.until(std.mem.allEqual(bool, &ended, true))) {
        for (try pace.poll(io, ms(200))) |event| {
            try testing.expect(event.kind != .attributes);
            if (event.kind != .removed) continue;
            for (files, ids, &ended) |file, id, *over| {
                if (event.id == id and std.mem.eql(u8, event.path, file)) over.* = true;
            }
        }
    }
    try wait.seen(&watcher, std.mem.allEqual(bool, &ended, true));
}

test "a filter the kernel refuses the root for is refused, and the watch keeps the one it had" {
    // inotify_add_watch(2): "EACCES Read access to the given file is not
    // permitted." It is asked of a path watched already too, and an
    // administrator is refused nothing.
    if (linux.geteuid() == 0) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "watched", .default_dir);
    const root = try tmp.dir.realPathFileAlloc(io, "watched", gpa);
    defer gpa.free(root);
    // Writes are not told, so the kernel is asked for them only once a
    // filter reads ignore files. Nothing else opens a root whose watch does
    // not recurse. The changed permissions are nothing to tell either.
    var watcher: lookout.Watcher = try .init(gpa, io, .{ .backend = .inotify, .kinds = .{ .modified = false, .attributes = false } });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{ .filter = .{ .ignore = &.{"*.old"} } });
    try wait.drain(&watcher, io);

    try tmp.dir.setFilePermissions(io, "watched", .fromMode(0), .{});
    const answer = watcher.refilter(io, id, .{ .ignore = &.{"*.new"}, .ignore_files = .{} });
    try tmp.dir.setFilePermissions(io, "watched", .fromMode(0o755), .{});
    try expect.failure(error.AccessDenied, answer);

    // The first filter still judges, and then the second does.
    const kept = try below(root, "a.new");
    defer gpa.free(kept);
    try tmp.dir.writeFile(io, .{ .sub_path = "watched/a.old", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "watched/a.new", .data = "" });
    var first = [_]Wanted{.{ .id = id, .kind = .created, .path = kept }};
    try expectOnly(&watcher, &first, &.{});

    try watcher.refilter(io, id, .{ .ignore = &.{"*.new"}, .ignore_files = .{} });
    const told = try below(root, "b.old");
    defer gpa.free(told);
    try tmp.dir.writeFile(io, .{ .sub_path = "watched/b.new", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "watched/b.old", .data = "" });
    var second = [_]Wanted{.{ .id = id, .kind = .created, .path = told }};
    try expectOnly(&watcher, &second, &.{});
}
