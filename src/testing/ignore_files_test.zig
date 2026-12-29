//! A watch's ignore files (`Filter.ignore_files`): read as git reads
//! them, read again when an event names one, an unreadable one listed,
//! and a read that runs out of memory a failure, never an answer.

const std = @import("std");
const builtin = @import("builtin");
const lookout = @import("../lookout.zig");
const CompiledFilter = @import("../CompiledFilter.zig");
const IgnoreState = @import("../IgnoreState.zig");
const wait = @import("timeout.zig");
const ms = wait.ms;
const Watcher = lookout.Watcher;
const testing = std.testing;
const shakedown = @import("shakedown");
const expect = shakedown.expect;

/// Polls until an event named `expected` is reported, when `wanted`, or
/// else until the system is past what was caused before (`wait.Pace`), and
/// says whether one was.
fn reported(w: *Watcher, io: std.Io, expected: []const u8, wanted: bool) !bool {
    var seen = false;
    var pace: wait.Pace = try .start(w);
    defer pace.end();
    while (try if (wanted) pace.until(seen) else pace.running()) {
        for (try pace.poll(io, ms(50))) |event| {
            if (std.mem.eql(u8, event.path, expected)) seen = true;
        }
    }
    return seen;
}

/// Writes `name` under `dir` and fails unless the watch reported it exactly
/// when `wanted` says it should, naming the backend and the stage.
fn expectWrite(w: *Watcher, io: std.Io, dir: std.Io.Dir, root: []const u8, stage: []const u8, name: []const u8, wanted: bool) !void {
    const got = try writeReported(w, io, dir, root, name, wanted);
    if (got == wanted) return;
    std.debug.print("{t}: with the ignore file {s}, {s} was {s}\n", .{ w.backend(), stage, name, if (got) "reported, and the ignore file excludes it" else "not reported, and nothing excludes it" });
    if (!got) return wait.missed(w);
    return error.TestUnexpectedResult;
}

/// Writes `name` under `dir` and says whether the watch reported it.
fn writeReported(w: *Watcher, io: std.Io, dir: std.Io.Dir, root: []const u8, name: []const u8, wanted: bool) !bool {
    try dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    const native = try testing.allocator.dupe(u8, name);
    defer testing.allocator.free(native);
    if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, native, '/', '\\');
    const full = try std.Io.Dir.path.join(testing.allocator, &.{ root, native });
    defer testing.allocator.free(full);
    return reported(w, io, full, wanted);
}

test "a .gitignore added, changed and removed under a live watch admits and drops the right trees" {
    const gpa = testing.allocator;
    const io = testing.io;
    // The rules are read again whether or not a write is told.
    const chosen = [_]lookout.Kinds{ .{}, .{ .modified = false, .attributes = false } };
    for (wait.backends) |backend| for (chosen) |kinds| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "build");
        try tmp.dir.createDirPath(io, "kept");
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        var watcher: Watcher = try .init(gpa, io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20), .kinds = kinds });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{ .recursive = true, .filter = .{ .ignore_files = .{} } });
        try wait.drain(&watcher, io);

        // No ignore file: every tree is the watch's.
        try expectWrite(&watcher, io, tmp.dir, root, "absent", "build/a.txt", true);
        try expectWrite(&watcher, io, tmp.dir, root, "absent", "kept/a.txt", true);

        // Added: what it names is dropped, what it does not is kept.
        try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "build/\n" });
        try wait.drain(&watcher, io);
        try expectWrite(&watcher, io, tmp.dir, root, "added", "build/b.txt", false);
        try expectWrite(&watcher, io, tmp.dir, root, "added", "kept/b.txt", true);

        // Changed: the tree it named is admitted again, and the one it
        // names now is dropped.
        try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "kept/\n" });
        try wait.drain(&watcher, io);
        try expectWrite(&watcher, io, tmp.dir, root, "changed", "build/c.txt", true);
        try expectWrite(&watcher, io, tmp.dir, root, "changed", "kept/c.txt", false);

        // Removed: every tree is the watch's again.
        try tmp.dir.deleteFile(io, ".gitignore");
        try wait.drain(&watcher, io);
        try expectWrite(&watcher, io, tmp.dir, root, "removed", "build/d.txt", true);
        try expectWrite(&watcher, io, tmp.dir, root, "removed", "kept/d.txt", true);
        try expect.equal(@as(usize, 0), watcher.unreadIgnoreFiles(id).len);
    };
}

test "a directory at the name of another is judged by its own ignore files" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (wait.backends) |backend| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "d");
        try tmp.dir.writeFile(io, .{ .sub_path = "d/.gitignore", .data = "*.log\n" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        var watcher: Watcher = try .init(gpa, io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{ .recursive = true, .filter = .{ .ignore_files = .{} } });
        try wait.drain(&watcher, io);
        try expectWrite(&watcher, io, tmp.dir, root, "in d", "d/a.log", false);

        // The file went with its directory.
        try tmp.dir.rename("d", tmp.dir, "moved", io);
        try tmp.dir.createDirPath(io, "d");
        try wait.drain(&watcher, io);
        try expectWrite(&watcher, io, tmp.dir, root, "moved with d", "d/b.log", true);
        try expectWrite(&watcher, io, tmp.dir, root, "moved with d", "moved/b.log", false);

        // And it comes back with it.
        try tmp.dir.rename("d", tmp.dir, "plain", io);
        try tmp.dir.rename("moved", tmp.dir, "d", io);
        try wait.drain(&watcher, io);
        try expectWrite(&watcher, io, tmp.dir, root, "moved back", "d/c.log", false);
        try expectWrite(&watcher, io, tmp.dir, root, "moved back", "plain/c.log", true);
    }
}

test "what was read of a directory goes with its name, and nothing else does" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d/deep");
    try tmp.dir.createDirPath(io, "kept");
    try tmp.dir.writeFile(io, .{ .sub_path = "d/.gitignore", .data = "*.log\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "kept/.gitignore", .data = "*.log\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const Path = struct {
        fn below(top: []const u8, parts: []const []const u8) ![]u8 {
            const rest = try std.Io.Dir.path.join(testing.allocator, parts);
            defer testing.allocator.free(rest);
            return std.Io.Dir.path.join(testing.allocator, &.{ top, rest });
        }
    };
    const d = try Path.below(root, &.{"d"});
    defer gpa.free(d);
    const in_d = try Path.below(root, &.{ "d", "deep", "a.log" });
    defer gpa.free(in_d);
    const in_kept = try Path.below(root, &.{ "kept", "a.log" });
    defer gpa.free(in_kept);
    const in_moved = try Path.below(root, &.{ "moved", "deep", "a.log" });
    defer gpa.free(in_moved);

    const state = try IgnoreState.create(gpa);
    defer state.destroy(io);
    var filter: CompiledFilter = try .compile(gpa, .{ .ignore_files = .{ .state = state } });
    defer filter.deinit();
    try testing.expect(try filter.excludes(io, root, in_d));
    try testing.expect(try filter.excludes(io, root, in_kept));

    try tmp.dir.rename("d", tmp.dir, "moved", io);
    try tmp.dir.deleteFile(io, "kept/.gitignore");
    // A write below the name, or a change to the directory's own metadata,
    // says nothing of what is there.
    filter.noticeEvent(root, d, .contents);
    try testing.expect(try filter.excludes(io, root, in_d));
    filter.noticeEvent(root, d, .name);
    try testing.expect(!try filter.excludes(io, root, in_d));
    try testing.expect(try filter.excludes(io, root, in_moved));
    try testing.expect(try filter.excludes(io, root, in_kept));
    try testing.expect(!state.changed);

    // Another tree at the root: nothing read of the last one stands.
    filter.noticeEvent(root, root, .name);
    try testing.expect(!try filter.excludes(io, root, in_kept));
}

test "an unread ignore file is listed no longer than its directory has the name" {
    // Windows has no mode bits to take reading away with.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d");
    try tmp.dir.writeFile(io, .{ .sub_path = "d/.gitignore", .data = "*.log\n" });
    {
        var unreadable = try tmp.dir.openFile(io, "d/.gitignore", .{});
        defer unreadable.close(io);
        try unreadable.setPermissions(io, .fromMode(0));
    }
    // A process that reads it anyway (root) has nothing to test.
    if (tmp.dir.readFileAlloc(io, "d/.gitignore", gpa, .limited(64))) |bytes| {
        gpa.free(bytes);
        return error.SkipZigTest;
    } else |_| {}
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const d = try std.Io.Dir.path.join(gpa, &.{ root, "d" });
    defer gpa.free(d);
    const log = try std.Io.Dir.path.join(gpa, &.{ d, "a.log" });
    defer gpa.free(log);

    const state = try IgnoreState.create(gpa);
    defer state.destroy(io);
    var filter: CompiledFilter = try .compile(gpa, .{ .ignore_files = .{ .state = state } });
    defer filter.deinit();
    try testing.expect(!try filter.excludes(io, root, log));
    try expect.equal(@as(usize, 1), state.unread.items.len);

    try tmp.dir.rename("d", tmp.dir, "moved", io);
    try tmp.dir.createDirPath(io, "d");
    filter.noticeEvent(root, d, .name);
    try expect.equal(@as(usize, 0), state.unread.items.len);
    try testing.expect(!try filter.excludes(io, root, log));
    try expect.equal(@as(usize, 0), state.unread.items.len);
}

test "a file that is there is matched once, and every path is answered as when its kind is not known" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Lines for directories alone, for either, and one that takes a
    // directory back.
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "build/\n*.log\nmixed\n!mixed/\n" });
    const files = [_][]const u8{ "build/a.o", "build/deep/b.o", "src/build", "src/a.zig", "src/a.log", "src/mixed" };
    const dirs = [_][]const u8{ "build", "build/deep", "src", "mixed", "src/x.log" };
    for (dirs) |name| try tmp.dir.createDirPath(io, name);
    for (files) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const state = try IgnoreState.create(gpa);
    defer state.destroy(io);
    var filter: CompiledFilter = try .compile(gpa, .{ .ignore_files = .{ .state = state } });
    defer filter.deinit();
    for ([_][]const []const u8{ &files, &dirs }, [_]std.Io.File.Kind{ .file, .directory }) |names, kind| {
        for (names) |name| {
            const native = try gpa.dupe(u8, name);
            defer gpa.free(native);
            if (builtin.target.os.tag == .windows) std.mem.replaceScalar(u8, native, '/', '\\');
            const subject = try std.Io.Dir.path.join(gpa, &.{ root, native });
            defer gpa.free(subject);
            const before = IgnoreState.test_access.matches;
            const known = try filter.excludesKnown(io, filter.policy, root, subject, .of(kind));
            const asked = IgnoreState.test_access.matches - before;
            try expect.equal(@as(usize, if (kind == .file) 1 else 2), asked);
            try expect.equal(try filter.excludes(io, root, subject), known);
        }
    }
    // One of them for sure, so that the answers are not all one.
    const object = try std.Io.Dir.path.join(gpa, &.{ root, "build", "a.o" });
    defer gpa.free(object);
    try testing.expect(try filter.excludesKnown(io, filter.policy, root, object, .file));
}

test "a changed file is matched once by the scan that finds it" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "build/\n" });
    for ([_][]const u8{ "changed", "same" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var watcher: Watcher = try .init(gpa, io, .{ .backend = .poll });
    defer watcher.deinit(io);
    _ = try watcher.add(io, root, .{ .recursive = true, .filter = .{ .ignore_files = .{} } });
    try watcher.impl.poll.scan(io, &watcher.batch);
    try expect.equal(@as(usize, 0), watcher.batch.events.items.len);

    try tmp.dir.writeFile(io, .{ .sub_path = "changed", .data = "longer" });
    const before = IgnoreState.test_access.matches;
    try watcher.impl.poll.scan(io, &watcher.batch);
    try expect.equal(@as(usize, 1), IgnoreState.test_access.matches - before);
    try expect.equal(@as(usize, 1), watcher.batch.events.items.len);
    try expect.equal(lookout.Kind.modified, watcher.batch.events.items[0].kind);
}

test "the removal of a directory that a line for directories names is reported" {
    const gpa = testing.allocator;
    const io = testing.io;
    for (wait.backends) |backend| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "build/\n" });
        try tmp.dir.createDirPath(io, "build");
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        const build = try std.Io.Dir.path.join(gpa, &.{ root, "build" });
        defer gpa.free(build);
        var watcher: Watcher = try .init(gpa, io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer watcher.deinit(io);
        _ = try wait.add(&watcher, io, root, .{ .recursive = true, .filter = .{ .ignore_files = .{} } });
        try wait.drain(&watcher, io);

        try tmp.dir.deleteDir(io, "build");
        // Gone, it is no directory, and no line names it. FSEvents reports
        // the removal of a path it knew, and it was not let into this one.
        const wanted = watcher.backend() != .fsevents;
        const got = try reported(&watcher, io, build, wanted);
        if (wanted and !got) return wait.missed(&watcher);
        try expect.equal(wanted, got);
    }
}

test "an ignore file is known by its name as the volume compares names" {
    const gpa = testing.allocator;
    const io = testing.io;
    const state = try IgnoreState.create(gpa);
    defer state.destroy(io);
    const names: lookout.Filter.IgnoreFiles = .{ .names = &.{ ".gitignore", ".\u{e9}t\u{e9}" }, .state = state };
    const root = if (builtin.target.os.tag == .windows) "C:\\w" else "/w";
    const Case = struct { name: []const u8, exact: bool, folded: bool };
    const cases = [_]Case{
        .{ .name = ".gitignore", .exact = true, .folded = true },
        .{ .name = ".GitIgnore", .exact = false, .folded = true },
        .{ .name = ".\u{c9}T\u{e9}", .exact = false, .folded = true },
        .{ .name = ".gitignor", .exact = false, .folded = false },
        .{ .name = ".gitignores", .exact = false, .folded = false },
        .{ .name = ".gitignor\xff", .exact = false, .folded = false },
    };
    for ([_]bool{ true, false }) |sensitive| {
        var filter: CompiledFilter = try .compilePolicy(gpa, .{ .ignore_files = names }, .{ .case_sensitive = sensitive });
        defer filter.deinit();
        for (cases) |case| {
            const subject = try std.Io.Dir.path.join(gpa, &.{ root, case.name });
            defer gpa.free(subject);
            state.changed = false;
            filter.noticeEvent(root, subject, .contents);
            try expect.equal(if (sensitive) case.exact else case.folded, state.changed);
        }
    }
    state.changed = false;
}

test "an unreadable ignore file is listed, not silently skipped" {
    // Windows has no mode bits to take reading away with.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    for (wait.backends) |backend| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.txt\n" });
        var unreadable = try tmp.dir.openFile(io, ".gitignore", .{});
        try unreadable.setPermissions(io, .fromMode(0));
        unreadable.close(io);
        defer {
            var restored = tmp.dir.openFile(io, ".gitignore", .{ .mode = .write_only }) catch null;
            if (restored) |*f| {
                f.setPermissions(io, .fromMode(0o644)) catch {};
                f.close(io);
            }
        }
        // A process that reads it anyway (root) has nothing to test.
        if (tmp.dir.readFileAlloc(io, ".gitignore", gpa, .limited(64))) |bytes| {
            gpa.free(bytes);
            return error.SkipZigTest;
        } else |_| {}
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        var watcher: Watcher = try .init(gpa, io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{ .filter = .{ .ignore_files = .{} } });
        try wait.drain(&watcher, io);

        // It counts as absent, as git warns and goes on: what it would
        // have excluded is reported.
        try testing.expect(try writeReported(&watcher, io, tmp.dir, root, "a.txt", true));
        const listed = watcher.unreadIgnoreFiles(id);
        const expected = try std.Io.Dir.path.join(gpa, &.{ root, ".gitignore" });
        defer gpa.free(expected);
        try expect.equal(@as(usize, 1), listed.len);
        try testing.expectEqualStrings(expected, listed[0]);
    }
}

test "an ignore file read out of memory fails the question, and never answers kept" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "deep/er");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.log\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "deep/.gitignore", .data = "er/\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const ignored_file = try std.Io.Dir.path.join(testing.allocator, &.{ root, "deep", "x.log" });
    defer testing.allocator.free(ignored_file);
    const ignored_dir = try std.Io.Dir.path.join(testing.allocator, &.{ root, "deep", "er", "y.txt" });
    defer testing.allocator.free(ignored_dir);

    // Every allocation the reading makes fails in turn: each question then
    // either fails or answers right.
    var fail_index: usize = 0;
    var failed_at_least_once = false;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index });
        const state = IgnoreState.create(failing.allocator()) catch {
            failed_at_least_once = true;
            continue;
        };
        defer state.destroy(io);
        var filter: CompiledFilter = try .compile(testing.allocator, .{ .ignore_files = .{ .state = state } });
        defer filter.deinit();
        var answered = true;
        for ([_][]const u8{ ignored_file, ignored_dir }) |subject| {
            const excluded = filter.excludes(io, root, subject) catch |err| switch (err) {
                error.OutOfMemory => {
                    answered = false;
                    failed_at_least_once = true;
                    continue;
                },
                error.Canceled => return err,
            };
            try testing.expect(excluded);
        }
        if (answered and !failing.has_induced_failure) break;
    }
    try testing.expect(failed_at_least_once);
}

test "an add whose filter is refused, or runs out of memory, gives back its reading of the ignore files once" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    {
        var watcher: Watcher = try .init(gpa, io, .{ .backend = .poll });
        defer watcher.deinit(io);
        for ([_]bool{ false, true }) |pending| {
            try expect.failure(error.InvalidPattern, watcher.add(io, root, .{ .pending = pending, .filter = .{ .ignore = &.{"[abc"}, .ignore_files = .{} } }));
            try expect.equal(@as(usize, 0), watcher.stats().watches);
        }
    }
    // Every allocation of the add fails in turn.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        {
            var watcher: Watcher = try .init(failing.allocator(), io, .{ .backend = .poll });
            defer watcher.deinit(io);
            if (watcher.add(io, root, .{ .filter = .{ .ignore = &.{"*.tmp"}, .ignore_files = .{} } })) |_| {} else |err| {
                try expect.equal(error.OutOfMemory, err);
                try expect.equal(@as(usize, 0), watcher.stats().watches);
            }
        }
        try expect.equal(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(fail_index > 0);
}

test "a refilter to ignore files whose filter is refused, or runs out of memory, leaves the watch working" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    for (wait.backends) |backend| {
        var watcher: Watcher = try .init(gpa, io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20) });
        defer watcher.deinit(io);
        const id = try wait.add(&watcher, io, root, .{ .recursive = true });
        try expect.failure(error.InvalidPattern, watcher.refilter(io, id, .{ .ignore = &.{"[abc"}, .ignore_files = .{} }));
        // The watch goes on under the filter it had, and reads no files.
        try expect.equal(@as(usize, 0), watcher.unreadIgnoreFiles(id).len);
        const name = try std.mem.concat(gpa, u8, &.{ "kept-", @tagName(backend) });
        defer gpa.free(name);
        try expectWrite(&watcher, io, tmp.dir, root, "refused", name, true);
        watcher.remove(io, id);
        try expect.equal(@as(usize, 0), watcher.stats().watches);

        // A pattern only the watch's own naming policy refuses: the watch
        // keeps no reading of files it was never given.
        const composing = try wait.add(&watcher, io, root, .{ .recursive = true, .identity = .{ .normalization = .nfc } });
        try expect.failure(error.InvalidPattern, watcher.refilter(io, composing, .{ .ignore = &.{"[x\u{301}]"}, .ignore_files = .{} }));
        try testing.expect(watcher.table.get(composing).?.ignore == null);
        watcher.remove(io, composing);
    }
    // Every allocation of the refilter fails in turn; the watch is polled
    // and removed after each.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(gpa, .{});
        {
            var watcher: Watcher = try .init(failing.allocator(), io, .{ .backend = .poll, .poll_interval = .fromMilliseconds(20) });
            defer watcher.deinit(io);
            const id = try watcher.add(io, root, .{ .recursive = true });
            failing.fail_index = failing.alloc_index + fail_index;
            const answer = watcher.refilter(io, id, .{ .ignore = &.{"*.tmp"}, .ignore_files = .{} });
            failing.fail_index = std.math.maxInt(usize);
            if (answer) |_| {
                _ = try watcher.poll(io, ms(0));
            } else |err| {
                try expect.equal(error.OutOfMemory, err);
                // Nor does a loss told later, which has the ignore files
                // read again, put the refused filter in force.
                try watcher.batch.deferChange(failing.allocator(), io, id, root, .overflow, null, .directory);
                _ = try watcher.poll(io, ms(0));
                var buffer: [32]u8 = undefined;
                const name = try std.mem.print(&buffer, "refused-{d}.tmp", .{fail_index});
                try expectWrite(&watcher, io, tmp.dir, root, "refused", name, true);
            }
            watcher.remove(io, id);
        }
        try expect.equal(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(fail_index > 0);
}

test "an overflow reads the ignore files again, so a change to one that was lost with the rest is in force" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "build");
    try tmp.dir.createDirPath(io, "kept");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "build/\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    // Every backend says a loss through the batch; the polling one is
    // where a test can say which change was lost.
    var watcher: Watcher = try .init(gpa, io, .{ .backend = .poll, .poll_interval = .fromMilliseconds(20) });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{ .recursive = true, .filter = .{ .ignore_files = .{} } });
    try wait.drain(&watcher, io);
    try expectWrite(&watcher, io, tmp.dir, root, "read", "build/a.txt", false);
    try expectWrite(&watcher, io, tmp.dir, root, "read", "kept/a.txt", true);

    // The change to the file is seen by the scan and thrown away, with the
    // mark it left, which is what an overflowing queue does to it.
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "kept/\n" });
    try watcher.impl.poll.scan(io, &watcher.batch);
    watcher.batch.discard(gpa, id);
    watcher.table.get(id).?.ignore.?.state.changed = false;
    try expectWrite(&watcher, io, tmp.dir, root, "changed unseen", "build/b.txt", false);

    // The notice alone puts the new rules in force, both ways.
    try watcher.batch.deferChange(gpa, io, id, root, .overflow, null, .directory);
    const events = try watcher.poll(io, ms(0));
    try testing.expect(events.len != 0);
    try expect.equal(lookout.Kind.overflow, events[0].kind);
    try expectWrite(&watcher, io, tmp.dir, root, "changed, and the loss told", "build/c.txt", true);
    try expectWrite(&watcher, io, tmp.dir, root, "changed, and the loss told", "kept/c.txt", false);
    // Answered once: the files are not read again until there is news.
    try testing.expect(!watcher.batch.changes_lost);
}

test "a tree the ignore files now admit and the system refuses is an overflow, and not every poll's failure" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "build");
    try tmp.dir.createDirPath(io, "kept");
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "build/\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var watcher: Watcher = try .init(gpa, io, .{ .backend = .poll, .poll_interval = .fromMilliseconds(20) });
    defer watcher.deinit(io);
    const id = try watcher.add(io, root, .{ .recursive = true, .filter = .{ .ignore_files = .{} } });
    try wait.drain(&watcher, io);

    const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .dirOpenDir, .n = 1, .path = .{ .suffix = "build" } } },
        .fault = .{ .fail = error.ProcessFdQuotaExceeded },
        .times = 0,
    }} });
    defer fio.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "nothing/\n" });
    var overflows: usize = 0;
    for (0..3) |_| {
        for (try watcher.poll(fio.io(), ms(0))) |event| {
            if (event.kind != .overflow) continue;
            try expect.equal(id, event.id);
            try testing.expectEqualStrings(root, event.path);
            overflows += 1;
        }
    }
    try expect.equal(@as(usize, 1), overflows);
    // What the watch had goes on.
    try expectWrite(&watcher, io, tmp.dir, root, "refused", "kept/a.txt", true);

    // Asked again without another change to the files, the tree is watched,
    // and what it missed until then is told.
    wait.hurry(&watcher);
    var again = false;
    for (try watcher.poll(io, ms(0))) |event| {
        if (event.kind == .overflow) again = true;
    }
    try testing.expect(again);
    try testing.expect(!watcher.table.get(id).?.ignore.?.owed);
    try expectWrite(&watcher, io, tmp.dir, root, "admitted", "build/a.txt", true);
}
