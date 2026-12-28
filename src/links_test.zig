//! Following symbolic links, on every backend this target runs. See
//! `AddOptions.follow_symlinks`.
//!
//! Each scenario watches `watched` under a scratch directory and keeps
//! what the links lead to beside it, in `outside`, so that a change
//! reported under the link can only have come through the link.

const std = @import("std");
const wait = @import("testing/timeout.zig");
const builtin = @import("builtin");
const lookout = @import("lookout.zig");
const ms = @import("testing/timeout.zig").ms;
const path_cmp = @import("path.zig");

const Kind = lookout.Kind;
const Watcher = lookout.Watcher;
const testing = std.testing;
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const gpa = testing.allocator;
const io = testing.io;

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

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    /// What every call on `watcher` goes through.
    io: std.Io,
    watcher: Watcher,

    fn init(backend: lookout.Backend) !Fixture {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "watched");
        try tmp.dir.createDirPath(io, "outside");
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);
        return .{
            .tmp = tmp,
            .root = root,
            .io = io,
            .watcher = try .init(gpa, std.testing.io, .{ .backend = backend, .poll_interval = .fromMilliseconds(20), .latency = .fromMilliseconds(20) }),
        };
    }

    fn deinit(f: *Fixture) void {
        f.watcher.deinit(f.io);
        gpa.free(f.root);
        f.tmp.cleanup();
        f.* = undefined;
    }

    /// The absolute path of `sub_path`, spelled as an event spells it.
    fn path(f: *const Fixture, sub_path: []const u8) ![]u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        defer parts.deinit(gpa);
        try parts.append(gpa, f.root);
        var it = std.mem.splitScalar(u8, sub_path, '/');
        while (it.next()) |part| try parts.append(gpa, part);
        return std.Io.Dir.path.join(gpa, parts.items);
    }

    fn watch(f: *Fixture, options: lookout.Watcher.AddOptions) !lookout.WatchId {
        const root = try f.path("watched");
        defer gpa.free(root);
        var with = options;
        with.recursive = true;
        with.follow_symlinks = true;
        const id = try wait.add(&f.watcher, f.io, root, with);
        try f.settle();
        return id;
    }

    fn write(f: *Fixture, sub_path: []const u8) !void {
        try f.tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "x" });
    }

    /// Makes `link` lead to the directory `target`. On Windows it is a
    /// junction, which needs no privilege where a symbolic link does, and
    /// is a link to lookout all the same.
    fn link(f: *Fixture, target: []const u8, at: []const u8) !void {
        const absolute = if (std.mem.eql(u8, target, ".")) try gpa.dupe(u8, f.root) else try f.path(target);
        defer gpa.free(absolute);
        if (builtin.target.os.tag != .windows) return f.tmp.dir.symLink(io, absolute, at, .{ .is_directory = true });
        try f.tmp.dir.createDir(io, at, .default_dir);
        const spelled = try f.path(at);
        defer gpa.free(spelled);
        try junction(spelled, absolute);
    }

    fn unlink(f: *Fixture, at: []const u8) !void {
        if (builtin.target.os.tag == .windows) return f.tmp.dir.deleteDir(io, at);
        try f.tmp.dir.deleteFile(io, at);
    }

    /// Drains whatever is pending (`wait.Pace`).
    fn settle(f: *Fixture) !void {
        try wait.drain(&f.watcher, f.io);
    }

    /// Polls until `sub_path` is reported -- as `kind`, or as anything
    /// when `kind` is null -- failing on any event at or below one of
    /// `forbidden` on the way.
    fn waitFor(f: *Fixture, sub_path: []const u8, kind: ?Kind, forbidden: []const []const u8) !void {
        const want = try f.path(sub_path);
        defer gpa.free(want);
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        // Ends by returning: a wait for the event itself (`wait.Pace.until`).
        while (try pace.until(false)) {
            for (try pace.poll(f.io, ms(100))) |event| {
                try f.allowed(event, forbidden);
                if (!path_cmp.eql(event.path, want)) continue;
                if (kind == null or kind.? == event.kind) return;
            }
        }
        std.debug.print("{s}: no {s} event for {s}\n", .{ @tagName(f.watcher.backend()), if (kind) |k| @tagName(k) else "", want });
        return wait.missed(&f.watcher);
    }

    /// Polls until the watcher holds `wanted` registrations, or more than
    /// `wanted` when `above` is set. A link's change can arrive as two
    /// events in two polls, and what is written below it is only seen
    /// once it is followed again.
    fn await(f: *Fixture, wanted: usize, above: bool) !void {
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        // Ends by returning: a wait for the registrations themselves.
        while (try pace.until(f.holds(wanted, above))) _ = try pace.poll(f.io, ms(100));
        // The poll that ends the wait may be the one that followed the link,
        // which reports nothing of it.
        if (f.holds(wanted, above)) return;
        std.debug.print("{s}: {d} registrations, wanted {s}{d}\n", .{ @tagName(f.watcher.backend()), f.watcher.stats().registrations, if (above) "more than " else "", wanted });
        return wait.missed(&f.watcher);
    }

    fn holds(f: *const Fixture, wanted: usize, above: bool) bool {
        const held = f.watcher.stats().registrations;
        return if (above) held > wanted else held == wanted;
    }

    /// Writes a new file in the directory `target` before each poll, until
    /// one is reported below `at`: for a link whose being followed nothing
    /// else says.
    fn reaches(f: *Fixture, target: []const u8, at: []const u8) !void {
        const below = try f.path(at);
        defer gpa.free(below);
        // A file written before a backend that lists follows the link is in
        // its first listing, and not reported.
        try f.settle();
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        var written: usize = 0;
        // Ends by returning: a wait for the event itself (`wait.Pace.until`).
        while (try pace.until(false)) : (written += 1) {
            var buffer: [64]u8 = undefined;
            try f.write(try std.mem.print(&buffer, "{s}/{d}.txt", .{ target, written }));
            for (try pace.poll(f.io, ms(100))) |event| {
                try f.allowed(event, &.{"outside"});
                if (path_cmp.within(below, event.path)) return;
            }
        }
        std.debug.print("{s}: nothing reported below {s}\n", .{ @tagName(f.watcher.backend()), below });
        return wait.missed(&f.watcher);
    }

    /// Listens until the system is past what came before (`wait.Pace`),
    /// failing on any event at or below `forbidden`.
    fn quiet(f: *Fixture, forbidden: []const []const u8) !void {
        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        while (try pace.running()) {
            for (try pace.poll(f.io, ms(100))) |event| try f.allowed(event, forbidden);
        }
    }

    fn allowed(f: *Fixture, event: lookout.Event, forbidden: []const []const u8) !void {
        for (forbidden) |sub_path| {
            const spelled = try f.path(sub_path);
            defer gpa.free(spelled);
            if (!path_cmp.within(spelled, event.path)) continue;
            std.debug.print("{s}: unexpected {s} event for {s}\n", .{ @tagName(f.watcher.backend()), @tagName(event.kind), event.path });
            return error.UnexpectedEvent;
        }
    }

    /// What a plain recursive watch of `watched` costs, with no links
    /// followed: the registrations a following watch must come back to.
    fn plainRegistrations(f: *Fixture, backend: lookout.Backend, filter: lookout.Filter) !usize {
        var plain = try Watcher.init(gpa, std.testing.io, .{ .backend = backend });
        defer plain.deinit(io);
        const root = try f.path("watched");
        defer gpa.free(root);
        _ = try wait.add(&plain, io, root, .{ .recursive = true, .filter = filter });
        return plain.stats().registrations;
    }
};

/// Turns the empty directory `at` into a junction leading to `target`,
/// both absolute: an `IO_REPARSE_TAG_MOUNT_POINT` reparse point set with
/// `FSCTL_SET_REPARSE_POINT`, which is what `mklink /J` does.
fn junction(at: []const u8, target: []const u8) !void {
    const w = std.os.windows;
    const nt_at = try std.unicode.wtf8ToWtf16LeAlloc(gpa, at);
    defer gpa.free(nt_at);
    const prefixed_at = try std.mem.concat(gpa, u16, &.{ std.unicode.wtf8ToWtf16LeStringLiteral("\\??\\"), nt_at });
    defer gpa.free(prefixed_at);
    var handle: w.HANDLE = undefined;
    var iosb: w.IO_STATUS_BLOCK = undefined;
    var object_name = w.UNICODE_STRING.init(prefixed_at);
    const attributes: w.OBJECT.ATTRIBUTES = .{ .RootDirectory = null, .ObjectName = &object_name };
    switch (w.ntdll.NtCreateFile(
        &handle,
        .{ .GENERIC = .{ .READ = true, .WRITE = true }, .STANDARD = .{ .SYNCHRONIZE = true } },
        &attributes,
        &iosb,
        null,
        .{ .NORMAL = true },
        .VALID_FLAGS,
        .OPEN,
        .{ .DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = true },
        null,
        0,
    )) {
        .SUCCESS => {},
        else => return error.Unexpected,
    }
    defer _ = w.ntdll.NtClose(handle);

    // REPARSE_DATA_BUFFER with its MountPointReparseBuffer: the tag, the
    // length of what follows the eight-byte header, four offsets and
    // lengths in bytes, then the NT name and the printed name, each
    // terminated. The lengths leave the terminators out.
    const print = try std.unicode.wtf8ToWtf16LeAlloc(gpa, target);
    defer gpa.free(print);
    const substitute = try std.mem.concat(gpa, u16, &.{ std.unicode.wtf8ToWtf16LeStringLiteral("\\??\\"), print });
    defer gpa.free(substitute);
    const names = (substitute.len + 1 + print.len + 1) * 2;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    const little = std.lang.Endian.little;
    try appendInt(u32, &data, 0xA000_0003, little);
    try appendInt(u16, &data, @intCast(8 + names), little);
    try appendInt(u16, &data, 0, little);
    try appendInt(u16, &data, 0, little);
    try appendInt(u16, &data, @intCast(substitute.len * 2), little);
    try appendInt(u16, &data, @intCast((substitute.len + 1) * 2), little);
    try appendInt(u16, &data, @intCast(print.len * 2), little);
    for ([_][]const u16{ substitute, print }) |name| {
        for (name) |unit| try appendInt(u16, &data, unit, little);
        try appendInt(u16, &data, 0, little);
    }
    switch (w.ntdll.NtFsControlFile(handle, null, null, null, &iosb, .SET_REPARSE_POINT, data.items.ptr, @intCast(data.items.len), null, 0)) {
        .SUCCESS => {},
        else => return error.Unexpected,
    }
}

fn appendInt(comptime T: type, data: *std.ArrayList(u8), value: T, endian: std.lang.Endian) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, endian);
    try data.appendSlice(gpa, &bytes);
}

test "a followed link reports what happens below it under its own path" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/target");
        try f.link("outside/target", "watched/link");
        _ = try f.watch(.{});

        try f.write("outside/target/inside.txt");
        try f.waitFor("watched/link/inside.txt", .created, &.{"outside"});
        try f.tmp.dir.createDirPath(io, "outside/target/sub");
        try f.write("outside/target/sub/deep.txt");
        try f.waitFor("watched/link/sub/deep.txt", .created, &.{"outside"});
    }
}

test "a link that leads back into the watch, or above it, is not walked again" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "watched/a");
        try f.link("watched", "watched/a/up");
        try f.link("watched/a", "watched/a/self");
        try f.link("watched/a", "watched/twin");
        try f.link(".", "watched/a/top");
        const plain = try f.plainRegistrations(backend, .none);
        _ = try f.watch(.{});
        // Every link here leads where the watch already is: following
        // none of them costs nothing beyond the watch itself.
        try expect.equal(plain, f.watcher.stats().registrations);

        const through = [_][]const u8{ "watched/a/up", "watched/a/self", "watched/twin", "watched/a/top" };
        try f.write("watched/a/file.txt");
        try f.waitFor("watched/a/file.txt", .created, &through);
        try f.quiet(&through);
    }
}

test "a link to a directory another link reached first takes over when that one goes" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/target");
        try f.link("outside/target", "watched/first");
        const plain = try f.plainRegistrations(backend, .none);
        _ = try f.watch(.{});
        try f.link("outside/target", "watched/second");
        try f.waitFor("watched/second", null, &.{});

        try f.write("outside/target/one.txt");
        try f.waitFor("watched/first/one.txt", .created, &.{"watched/second/one.txt"});

        try f.unlink("watched/first");
        try f.waitFor("watched/first", null, &.{});
        try f.await(plain, true);
        try f.write("outside/target/two.txt");
        try f.waitFor("watched/second/two.txt", .created, &.{"watched/first/two.txt"});
    }
}

test "a link made after the watch is followed" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/target/old");
        _ = try f.watch(.{});
        const plain = f.watcher.stats().registrations;
        try f.link("outside/target", "watched/link");
        try f.waitFor("watched/link", null, &.{});
        try f.await(plain, true);

        try f.write("outside/target/new.txt");
        try f.waitFor("watched/link/new.txt", .created, &.{"outside"});
        try f.write("outside/target/old/deeper.txt");
        try f.waitFor("watched/link/old/deeper.txt", .created, &.{"outside"});
    }
}

test "a link changed to lead elsewhere is reported on its path and follows the new directory" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/one");
        // A target of another length, so that the change shows in a
        // listing of the link's own metadata as well.
        try f.tmp.dir.createDirPath(io, "outside/second");
        try f.link("outside/one", "watched/link");
        const id = try f.watch(.{});
        const followed = f.watcher.stats().registrations;

        try f.unlink("watched/link");
        try f.link("outside/second", "watched/link");
        try f.waitFor("watched/link", null, &.{});
        try f.await(followed, false);

        try f.write("outside/one/old.txt");
        try f.write("outside/second/new.txt");
        try f.waitFor("watched/link/new.txt", .created, &.{ "outside", "watched/link/old.txt" });
        try f.quiet(&.{"watched/link/old.txt"});
        f.watcher.remove(f.io, id);
        try expect.equal(@as(usize, 0), f.watcher.stats().registrations);
    }
}

test "a link that leads nowhere is an entry until it is changed to lead somewhere" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/target");
        try f.link("outside/missing", "watched/link");
        _ = try f.watch(.{});
        const plain = try f.plainRegistrations(backend, .none);
        try expect.equal(plain, f.watcher.stats().registrations);

        try f.unlink("watched/link");
        try f.link("outside/target", "watched/link");
        try f.waitFor("watched/link", null, &.{});
        try f.await(plain, true);
        try f.write("outside/target/now.txt");
        try f.waitFor("watched/link/now.txt", .created, &.{"outside"});
    }
}

test "removing a followed link stops watching what it led to" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/target");
        try f.link("outside/target", "watched/link");
        const plain = try f.plainRegistrations(backend, .none);
        _ = try f.watch(.{});
        try testing.expect(f.watcher.stats().registrations > plain);

        try f.unlink("watched/link");
        try f.waitFor("watched/link", null, &.{});
        try f.await(plain, false);
        try f.write("outside/target/after.txt");
        try f.quiet(&.{ "watched/link", "outside" });
    }
}

test "a link past the most a watch follows is reported unwatched" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/one");
        try f.tmp.dir.createDirPath(io, "outside/two");
        try f.link("outside/one", "watched/first");
        try f.link("outside/two", "watched/second");
        const root = try f.path("watched");
        defer gpa.free(root);
        _ = try wait.add(&f.watcher, f.io, root, .{ .recursive = true, .follow_symlinks = true, .max_followed_links = 1 });

        var pace: wait.Pace = try .start(&f.watcher);
        defer pace.end();
        var unwatched: ?[]u8 = null;
        defer if (unwatched) |p| gpa.free(p);
        while (try pace.until(unwatched != null)) {
            for (try pace.poll(f.io, ms(100))) |event| {
                if (event.kind != .unwatched) continue;
                try testing.expectEqual(@as(?lookout.Refusal, .link_limit), event.refusal);
                if (unwatched == null) unwatched = try gpa.dupe(u8, event.path);
            }
        }
        const hole = unwatched orelse return wait.missed(&f.watcher);
        // Which of the two is listed first is the file system's to say;
        // the other one is followed.
        const first = try f.path("watched/first");
        defer gpa.free(first);
        const first_is_hole = path_cmp.eql(hole, first);
        const written: []const u8 = if (first_is_hole) "outside/two/seen.txt" else "outside/one/seen.txt";
        const expected: []const u8 = if (first_is_hole) "watched/second/seen.txt" else "watched/first/seen.txt";
        try f.write(written);
        try f.waitFor(expected, .created, &.{});
    }
}

test "a link that cannot be asked where it leads for the moment fails no poll, and is followed after" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/target");
        const id = try f.watch(.{});
        const root = try f.path("watched");
        defer gpa.free(root);

        const fio = try shakedown.FaultIo.init(gpa, io, .{ .plan = &.{.{
            .at = .{ .nth = .{ .call = .dirRealPathFile, .n = 1, .path = .{ .suffix = "link" } } },
            .fault = .{ .fail = error.SystemResources },
            .times = 0,
        }} });
        defer fio.deinit();
        try f.link("outside/target", "watched/link");
        var overflows: usize = 0;
        {
            var pace: wait.Pace = try .start(&f.watcher);
            defer pace.end();
            while (try pace.past(overflows != 0)) {
                wait.hurry(&f.watcher);
                for (try pace.poll(fio.io(), ms(20))) |event| {
                    try testing.expect(event.kind != .unwatched);
                    if (event.kind != .overflow) continue;
                    try expect.equal(id, event.id);
                    try testing.expectEqualStrings(root, event.path);
                    overflows += 1;
                }
            }
        }
        try expect.equal(@as(usize, 1), overflows);
        try testing.expect(f.watcher.following.items[0].owed);

        wait.hurry(&f.watcher);
        try f.waitFor("watched", .overflow, &.{});
        try testing.expect(!f.watcher.following.items[0].owed);
        try f.write("outside/target/seen.txt");
        try f.waitFor("watched/link/seen.txt", .created, &.{});
    }
}

test "a followed link's changes pass through the watch's filter" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/target");
        try f.tmp.dir.createDirPath(io, "outside/other");
        try f.tmp.dir.createDirPath(io, "watched/skipped");
        try f.link("outside/target", "watched/link");
        try f.link("outside/other", "watched/skipped/link");
        const filter: lookout.Filter = .{ .ignore = &.{ "*.tmp", "skipped" } };
        const plain = try f.plainRegistrations(backend, filter);
        const id = try f.watch(.{ .filter = filter });

        try f.write("outside/target/a.tmp");
        try f.write("outside/target/b.txt");
        try f.write("outside/other/c.txt");
        try f.waitFor("watched/link/b.txt", .created, &.{ "watched/link/a.tmp", "watched/skipped", "outside" });

        // A filter that leaves the link out lets go of what it led to.
        try f.watcher.refilter(f.io, id, .{ .ignore = &.{ "*.tmp", "skipped", "link" } });
        try expect.equal(plain, f.watcher.stats().registrations);
        try f.write("outside/target/d.txt");
        try f.quiet(&.{ "watched/link", "outside" });
    }
}

test "a followed link goes as deep as it is spelled, and a link at the depth is an entry" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/target/in");
        try f.tmp.dir.createDirPath(io, "outside/other");
        try f.tmp.dir.createDirPath(io, "watched/a");
        try f.link("outside/target", "watched/link");
        try f.link("outside/other", "watched/a/link");
        _ = try f.watch(.{ .filter = .{ .max_depth = 2 } });

        try f.write("outside/target/in/deep.txt");
        try f.write("outside/other/deep.txt");
        try f.write("outside/target/near.txt");
        try f.waitFor("watched/link/near.txt", .created, &.{ "watched/link/in/deep.txt", "watched/a/link", "outside" });
        try f.quiet(&.{ "watched/link/in/deep.txt", "watched/a/link", "outside" });
    }
}

test "a link whose own name the filter leaves out is followed when it appears, and let go of when it goes" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/target");
        _ = try f.watch(.{ .filter = .{ .only = &.{"**/*.txt"} } });
        const plain = f.watcher.stats().registrations;

        try f.link("outside/target", "watched/link");
        try f.await(plain, true);
        try f.write("outside/target/a.log");
        try f.write("outside/target/b.txt");
        try f.waitFor("watched/link/b.txt", .created, &.{ "watched/link/a.log", "outside" });

        try f.unlink("watched/link");
        try f.await(plain, false);
        try f.write("outside/target/c.txt");
        try f.quiet(&.{ "watched/link", "outside" });
    }
}

test "a link inside a directory whose name the filter leaves out is followed when the directory appears" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/target");
        try f.tmp.dir.createDirPath(io, "outside/made");
        try f.link("outside/target", "outside/made/link");
        _ = try f.watch(.{ .filter = .{ .only = &.{"**/*.txt"} } });

        try f.tmp.dir.rename("outside/made", f.tmp.dir, "watched/made", io);
        // The directory costs a registration of its own on some backends, so
        // no count says the link is followed: a write below it does.
        try f.reaches("outside/target", "watched/made/link");
    }
}

test "a link the filter leaves out that is changed to lead elsewhere follows the new directory" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/one");
        try f.tmp.dir.createDirPath(io, "outside/second");
        try f.link("outside/one", "watched/link");
        _ = try f.watch(.{ .filter = .{ .only = &.{"**/*.txt"} } });

        try f.unlink("watched/link");
        try f.link("outside/second", "watched/link");
        try f.reaches("outside/second", "watched/link");
        try f.write("outside/one/old.txt");
        try f.quiet(&.{ "watched/link/old.txt", "outside" });
    }
}

test "a pending watch follows the links of the directory it becomes" {
    for (backends) |backend| {
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/target");
        const later = try f.path("later");
        defer gpa.free(later);
        _ = try wait.add(&f.watcher, f.io, later, .{ .pending = true, .recursive = true, .follow_symlinks = true });
        try f.tmp.dir.createDirPath(io, "later");
        try f.link("outside/target", "later/link");
        try f.waitFor("later", .created, &.{});
        try f.settle();

        try f.write("outside/target/x.txt");
        try f.waitFor("later/link/x.txt", .created, &.{"outside"});
    }
}

test "a watch that follows a link produces no checkpoint" {
    for (backends) |backend| {
        if (!lookout.tracksCheckpoint(backend)) continue;
        var f = try Fixture.init(backend);
        defer f.deinit();
        try f.tmp.dir.createDirPath(io, "outside/target");
        _ = try f.watch(.{});
        var before = (try f.watcher.checkpoint(gpa)) orelse return error.TestUnexpectedResult;
        before.deinit();
        const plain = f.watcher.stats().registrations;
        try f.link("outside/target", "watched/link");
        try f.waitFor("watched/link", null, &.{});
        try f.await(plain, true);
        try testing.expect(try f.watcher.checkpoint(gpa) == null);
    }
}
